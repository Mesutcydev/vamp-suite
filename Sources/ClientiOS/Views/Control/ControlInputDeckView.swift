import SharedModels
import SharedUtilities
import SwiftUI

/// Visual theme for Vamp Control's unified Mac keyboard and trackpad deck.
/// Persisted via `@AppStorage(ControlKeyboardTheme.storageKey)` and shared between
/// Settings (`ControlSettingsView`) and the live deck gear menu.
enum ControlKeyboardTheme: String, CaseIterable, Identifiable {
    /// Default sculpted graphite mechanical keycaps with crimson `esc` and ivory `return`.
    case vampStudio = "vamp-studio"
    /// Translucent optical Liquid Glass matching Vamp Control's clear `.glassEffect` language.
    case liquidGlass = "liquid-glass"
    /// Matte Space Black MacBook Pro chiclet keycaps with physical Caps LED & OLED Touch Bar.
    case spaceBlack = "space-black"
    /// White keys with black outlines. Never picked by itself: it comes with the app's Paper theme.
    case paper

    /// The themes offered in the gear menu.
    static let choices: [Self] = [.vampStudio, .liquidGlass, .spaceBlack]

    static let storageKey = "control.keyboard.theme"

    var id: String { rawValue }

    var displayName: LocalizedStringKey {
        switch self {
        case .vampStudio: "Vamp Studio"
        case .liquidGlass: "Liquid Glass"
        case .spaceBlack: "Space Black"
        case .paper: "Paper"
        }
    }

    var menuSymbol: String {
        switch self {
        case .vampStudio: "keyboard"
        case .liquidGlass: "sparkles.rectangle.stack"
        case .spaceBlack: "laptopcomputer"
        case .paper: "squareshape.split.3x3"
        }
    }
}

/// Persisted tracking speed preset for Vamp Control's built-in trackpad deck and
/// full-screen trackpad overlay. Editable in Settings and live inside the deck gear menu.
enum ControlTrackpadSpeed: String, CaseIterable, Identifiable {
    case slow = "slow"
    case normal = "normal"
    case fast = "fast"
    case max = "max"

    static let storageKey = "control.trackpad.speed"

    var id: String { rawValue }

    var displayName: LocalizedStringKey {
        switch self {
        case .slow: "Slow"
        case .normal: "Normal"
        case .fast: "Fast"
        case .max: "Max"
        }
    }

    var multiplier: Double {
        switch self {
        case .slow: 0.65
        case .normal: 1.0
        case .fast: 1.45
        case .max: 2.0
        }
    }
}

/// Frame-rate-independent MacBook-style velocity curve for touch trackpad movement.
/// Evaluates finger velocity in points/second so 60Hz and 120Hz ProMotion displays feel
/// identical: sub-pixel precision on slow drags and full-screen traversal on quick flicks.
enum ControlTrackpadDynamics {
    static func gain(
        velocityPointsPerSecond speed: Double,
        userSensitivity: Double,
        appliesFullAcceleration: Bool
    ) -> Double {
        let clampedSens = (userSensitivity.isFinite && userSensitivity > 0) ? userSensitivity : 1.0
        let s = max(0, speed.isFinite ? speed : 0)

        let curve: Double
        if appliesFullAcceleration {
            // Screen Sharing (RFB) applies no velocity acceleration on its own:
            //   0..90 pt/s    -> 0.90x .. 1.15x (fine precision)
            //  90..550 pt/s   -> 1.15x .. 2.35x (natural glide)
            // 550..1600+ pt/s -> 2.35x .. 4.10x (single-flick full-display sweep)
            if s <= 90 {
                curve = 0.90 + (s / 90.0) * 0.25
            } else if s <= 550 {
                let t = (s - 90.0) / 460.0
                curve = 1.15 + t * 1.20
            } else {
                let t = min((s - 550.0) / 1050.0, 1.0)
                curve = 2.35 + t * 1.75
            }
            return 1.65 * curve * clampedSens
        } else {
            // Vamp Sync (WebRTC) already applies PointerDynamics.accelerate downstream;
            // apply a gentler velocity ramp here so both transports match in feel.
            if s <= 90 {
                curve = 0.88 + (s / 90.0) * 0.22
            } else if s <= 600 {
                let t = (s - 90.0) / 510.0
                curve = 1.10 + t * 0.85
            } else {
                let t = min((s - 600.0) / 1000.0, 1.0)
                curve = 1.95 + t * 0.70
            }
            return 1.45 * curve * clampedSens
        }
    }
}

#if canImport(UIKit)
import UIKit

// MARK: - Public Surface & Configuration Types

/// Active surface inside Vamp Control's unified bottom input deck.
enum ControlDeckSurfaceMode: Equatable, Hashable {
    case trackpad
    case keyboard
    case keyboardAndTrackpad
    /// Write on the iPhone keyboard, then send the text to the Mac.
    case systemKeyboard

    static let prefersMacKeysKey = "control.keyboard.prefersMacKeys"

    /// Stable string used to persist the Duo deck preference per hinge pose.
    var storageValue: String {
        switch self {
        case .trackpad: return "trackpad"
        case .keyboard: return "keyboard"
        case .keyboardAndTrackpad: return "keyboardAndTrackpad"
        case .systemKeyboard: return "systemKeyboard"
        }
    }

    init(storageValue: String) {
        switch storageValue {
        case "keyboard": self = .keyboard
        case "keyboardAndTrackpad": self = .keyboardAndTrackpad
        case "systemKeyboard": self = .systemKeyboard
        default: self = .trackpad
        }
    }

    /// What a Keyboard button opens: the iPhone keyboard, until the person picks the Mac keys.
    static var preferredKeyboard: Self {
        UserDefaults.standard.bool(forKey: prefersMacKeysKey) ? .keyboard : .systemKeyboard
    }
}

/// Visual layout mode for the input deck.
enum ControlDeckLayoutStyle: Equatable {
    /// Floating bottom deck on regular iPhones, iPads, and flat foldable displays.
    /// Includes a top grabber handle for tap- or swipe-to-dismiss.
    case sheet
    /// Full-pane deck occupying the lower (laptop pose) or trailing (book pose) half
    /// of a half-folded iPhone Duo.
    case duoPane
}

/// Active keycap layer inside the 5-row Mac hardware keyboard.
enum ControlMacKeyboardLayer: String, CaseIterable, Identifiable {
    case abc = "ABC"
    case symbols = "123"
    case fn = "Fn"

    var id: String { rawValue }

    var menuTitle: LocalizedStringKey {
        switch self {
        case .abc: "ABC · QWERTY"
        case .symbols: "123 · Symbols & Arrows"
        case .fn: "Fn · F1–F12 & Nav"
        }
    }
}

/// Quick one-tap Mac shortcut shown in the deck's horizontally scrollable utility bar.
struct ControlDeckShortcut: Identifiable, Hashable {
    let id: String
    let label: String
    let accessibilityName: String
    let keyCode: UInt16
    let modifiers: KeyboardModifierFlags

    static let keyboardDefaults: [ControlDeckShortcut] = [
        ControlDeckShortcut(id: "ctrl-c", label: "⌃C", accessibilityName: "Control C", keyCode: 8, modifiers: [.control]),
        ControlDeckShortcut(id: "cmd-c", label: "⌘C", accessibilityName: "Copy", keyCode: 8, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-v", label: "⌘V", accessibilityName: "Paste", keyCode: 9, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-z", label: "⌘Z", accessibilityName: "Undo", keyCode: 6, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-a", label: "⌘A", accessibilityName: "Select All", keyCode: 0, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-space", label: "⌘␣", accessibilityName: "Spotlight", keyCode: 49, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-tab", label: "⌘⇥", accessibilityName: "Switch Apps", keyCode: 48, modifiers: [.command]),
        ControlDeckShortcut(id: "mission-control", label: "⌃↑", accessibilityName: "Mission Control", keyCode: 126, modifiers: [.control]),
        ControlDeckShortcut(id: "space-left", label: "⌃←", accessibilityName: "Previous Desktop", keyCode: 123, modifiers: [.control]),
        ControlDeckShortcut(id: "space-right", label: "⌃→", accessibilityName: "Next Desktop", keyCode: 124, modifiers: [.control]),
        ControlDeckShortcut(id: "cmd-s", label: "⌘S", accessibilityName: "Save", keyCode: 1, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-w", label: "⌘W", accessibilityName: "Close Window", keyCode: 13, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-shift-3", label: "⌘⇧3", accessibilityName: "Screenshot", keyCode: 20, modifiers: [.command, .shift]),
        ControlDeckShortcut(id: "cmd-shift-4", label: "⌘⇧4", accessibilityName: "Area Screenshot", keyCode: 21, modifiers: [.command, .shift])
    ]

    static let trackpadDefaults: [ControlDeckShortcut] = [
        ControlDeckShortcut(id: "esc", label: "esc", accessibilityName: "Escape", keyCode: 53, modifiers: []),
        ControlDeckShortcut(id: "return", label: "↵", accessibilityName: "Return", keyCode: 36, modifiers: []),
        ControlDeckShortcut(id: "ctrl-c", label: "⌃C", accessibilityName: "Control C", keyCode: 8, modifiers: [.control]),
        ControlDeckShortcut(id: "cmd-c", label: "⌘C", accessibilityName: "Copy", keyCode: 8, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-v", label: "⌘V", accessibilityName: "Paste", keyCode: 9, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-z", label: "⌘Z", accessibilityName: "Undo", keyCode: 6, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-space", label: "⌘␣", accessibilityName: "Spotlight", keyCode: 49, modifiers: [.command]),
        ControlDeckShortcut(id: "cmd-tab", label: "⌘⇥", accessibilityName: "Switch Apps", keyCode: 48, modifiers: [.command]),
        ControlDeckShortcut(id: "mission-control", label: "⌃↑", accessibilityName: "Mission Control", keyCode: 126, modifiers: [.control]),
        ControlDeckShortcut(id: "space-left", label: "⌃←", accessibilityName: "Previous Desktop", keyCode: 123, modifiers: [.control]),
        ControlDeckShortcut(id: "space-right", label: "⌃→", accessibilityName: "Next Desktop", keyCode: 124, modifiers: [.control])
    ]
}

// MARK: - Keycap Descriptor Model

/// Declarative spec for a single keycap in the 5-row Mac hardware keyboard.
struct ControlMacKeySpec: Identifiable, Hashable {
    enum Kind: Hashable {
        case character(keyCode: UInt16, primary: String, secondary: String?, isLetter: Bool)
        case directSymbol(keyCode: UInt16, label: String, shifted: Bool)
        case special(keyCode: UInt16, label: String?, symbol: String?, accessibilityName: String, repeats: Bool)
        case modifier(flag: KeyboardModifierFlags, label: String?, symbol: String?, activeSymbol: String?, accessibilityName: String)
        case capsLock
    }

    let id: String
    let kind: Kind
    /// Relative horizontal weight inside its row.
    let weight: CGFloat
    /// Utility/control keys use a subtly deeper keycap tone than alpha/numeric keys.
    let isControlTone: Bool

    var isEscKey: Bool {
        if case .special(let keyCode, _, _, _, _) = kind { return keyCode == 53 }
        return false
    }

    var isReturnKey: Bool {
        if case .special(let keyCode, _, _, _, _) = kind { return keyCode == 36 }
        return false
    }

    var isSpaceKey: Bool {
        if case .special(let keyCode, _, _, _, _) = kind { return keyCode == 49 }
        return false
    }

    var isCapsLockKey: Bool {
        if case .capsLock = kind { return true }
        return false
    }

    var isBottomRowModifierGlyph: Bool {
        if case .modifier(_, let label, let symbol, _, _) = kind {
            return symbol == nil && label != nil
        }
        return false
    }

    static func dual(_ id: String, keyCode: UInt16, primary: String, secondary: String, weight: CGFloat = 1.0) -> Self {
        Self(id: id, kind: .character(keyCode: keyCode, primary: primary, secondary: secondary, isLetter: false), weight: weight, isControlTone: false)
    }

    static func letter(_ char: String, keyCode: UInt16, weight: CGFloat = 1.0) -> Self {
        Self(id: "key-\(char)", kind: .character(keyCode: keyCode, primary: char, secondary: nil, isLetter: true), weight: weight, isControlTone: false)
    }

    static func symbolKey(_ id: String, keyCode: UInt16, label: String, shifted: Bool, weight: CGFloat = 1.0) -> Self {
        Self(id: id, kind: .directSymbol(keyCode: keyCode, label: label, shifted: shifted), weight: weight, isControlTone: false)
    }

    static func special(
        _ id: String,
        keyCode: UInt16,
        label: String? = nil,
        symbol: String? = nil,
        name: String,
        weight: CGFloat,
        repeats: Bool = false,
        controlTone: Bool = true
    ) -> Self {
        Self(id: id, kind: .special(keyCode: keyCode, label: label, symbol: symbol, accessibilityName: name, repeats: repeats), weight: weight, isControlTone: controlTone)
    }

    static func modifier(
        _ id: String,
        flag: KeyboardModifierFlags,
        label: String? = nil,
        symbol: String? = nil,
        activeSymbol: String? = nil,
        name: String,
        weight: CGFloat
    ) -> Self {
        Self(id: id, kind: .modifier(flag: flag, label: label, symbol: symbol, activeSymbol: activeSymbol, accessibilityName: name), weight: weight, isControlTone: true)
    }
}

/// Complete 5-row ANSI Mac keyboard definitions across ABC, 123 (Symbols + Arrows), and Fn layers.
enum ControlMacKeyboardLayout {
    static func rows(for layer: ControlMacKeyboardLayer) -> [[ControlMacKeySpec]] {
        switch layer {
        case .abc: abcRows
        case .symbols: symbolRows
        case .fn: fnRows
        }
    }

    static let abcRows: [[ControlMacKeySpec]] = [
        // Row 1: Dual-legend number row (`~ through 0))
        [
            .dual("grave", keyCode: 50, primary: "`", secondary: "~"),
            .dual("1", keyCode: 18, primary: "1", secondary: "!"),
            .dual("2", keyCode: 19, primary: "2", secondary: "@"),
            .dual("3", keyCode: 20, primary: "3", secondary: "#"),
            .dual("4", keyCode: 21, primary: "4", secondary: "$"),
            .dual("5", keyCode: 23, primary: "5", secondary: "%"),
            .dual("6", keyCode: 22, primary: "6", secondary: "^"),
            .dual("7", keyCode: 26, primary: "7", secondary: "&"),
            .dual("8", keyCode: 28, primary: "8", secondary: "*"),
            .dual("9", keyCode: 25, primary: "9", secondary: "("),
            .dual("0", keyCode: 29, primary: "0", secondary: ")")
        ],
        // Row 2: Tab + QWERTY
        [
            .special("tab", keyCode: 48, symbol: "arrow.right.to.line", name: "Tab", weight: 1.25),
            .letter("q", keyCode: 12),
            .letter("w", keyCode: 13),
            .letter("e", keyCode: 14),
            .letter("r", keyCode: 15),
            .letter("t", keyCode: 17),
            .letter("y", keyCode: 16),
            .letter("u", keyCode: 32),
            .letter("i", keyCode: 34),
            .letter("o", keyCode: 31),
            .letter("p", keyCode: 35)
        ],
        // Row 3: Caps Lock + ASDFGHJKL
        [
            ControlMacKeySpec(id: "capslock", kind: .capsLock, weight: 1.65, isControlTone: true),
            .letter("a", keyCode: 0, weight: 1.05),
            .letter("s", keyCode: 1, weight: 1.05),
            .letter("d", keyCode: 2, weight: 1.05),
            .letter("f", keyCode: 3, weight: 1.05),
            .letter("g", keyCode: 5, weight: 1.05),
            .letter("h", keyCode: 4, weight: 1.05),
            .letter("j", keyCode: 38, weight: 1.05),
            .letter("k", keyCode: 40, weight: 1.05),
            .letter("l", keyCode: 37, weight: 1.05)
        ],
        // Row 4: Shift + ZXCVBNM + Delete (hold to repeat)
        [
            .modifier("shift", flag: .shift, symbol: "shift", activeSymbol: "shift.fill", name: "Shift", weight: 1.65),
            .letter("z", keyCode: 6),
            .letter("x", keyCode: 7),
            .letter("c", keyCode: 8),
            .letter("v", keyCode: 9),
            .letter("b", keyCode: 11),
            .letter("n", keyCode: 45),
            .letter("m", keyCode: 46),
            .special("delete", keyCode: 51, symbol: "delete.left", name: "Delete", weight: 2.45, repeats: true)
        ],
        // Row 5: Mac modifiers + Space + Return
        [
            .special("esc", keyCode: 53, label: "esc", name: "Escape", weight: 1.35),
            .modifier("ctrl", flag: .control, label: "⌃", name: "Control", weight: 1.10),
            .modifier("opt", flag: .option, label: "⌥", name: "Option", weight: 1.10),
            .modifier("cmd", flag: .command, label: "⌘", name: "Command", weight: 1.30),
            .special("space", keyCode: 49, label: "space", name: "Space", weight: 3.70, repeats: true, controlTone: false),
            .special("return", keyCode: 36, label: "return", name: "Return", weight: 2.55)
        ]
    ]

    static let symbolRows: [[ControlMacKeySpec]] = [
        // Row 1: All standard ANSI punctuation with shifted legends
        [
            .dual("minus", keyCode: 27, primary: "-", secondary: "_"),
            .dual("equal", keyCode: 24, primary: "=", secondary: "+"),
            .dual("lbracket", keyCode: 33, primary: "[", secondary: "{"),
            .dual("rbracket", keyCode: 30, primary: "]", secondary: "}"),
            .dual("backslash", keyCode: 42, primary: "\\", secondary: "|"),
            .dual("semicolon", keyCode: 41, primary: ";", secondary: ":"),
            .dual("quote", keyCode: 39, primary: "'", secondary: "\""),
            .dual("comma", keyCode: 43, primary: ",", secondary: "<"),
            .dual("period", keyCode: 47, primary: ".", secondary: ">"),
            .dual("slash", keyCode: 44, primary: "/", secondary: "?"),
            .dual("tilde", keyCode: 50, primary: "`", secondary: "~")
        ],
        // Row 2: One-tap shifted number symbols
        [
            .symbolKey("bang", keyCode: 18, label: "!", shifted: true),
            .symbolKey("at", keyCode: 19, label: "@", shifted: true),
            .symbolKey("hash", keyCode: 20, label: "#", shifted: true),
            .symbolKey("dollar", keyCode: 21, label: "$", shifted: true),
            .symbolKey("percent", keyCode: 23, label: "%", shifted: true),
            .symbolKey("caret", keyCode: 22, label: "^", shifted: true),
            .symbolKey("amp", keyCode: 26, label: "&", shifted: true),
            .symbolKey("star", keyCode: 28, label: "*", shifted: true),
            .symbolKey("lparen", keyCode: 25, label: "(", shifted: true),
            .symbolKey("rparen", keyCode: 29, label: ")", shifted: true)
        ],
        // Row 3: One-tap coding & shell symbols
        [
            .symbolKey("underscore", keyCode: 27, label: "_", shifted: true),
            .symbolKey("plus", keyCode: 24, label: "+", shifted: true),
            .symbolKey("lbrace", keyCode: 33, label: "{", shifted: true),
            .symbolKey("rbrace", keyCode: 30, label: "}", shifted: true),
            .symbolKey("pipe", keyCode: 42, label: "|", shifted: true),
            .symbolKey("colon", keyCode: 41, label: ":", shifted: true),
            .symbolKey("dquote", keyCode: 39, label: "\"", shifted: true),
            .symbolKey("lt", keyCode: 43, label: "<", shifted: true),
            .symbolKey("gt", keyCode: 47, label: ">", shifted: true),
            .symbolKey("question", keyCode: 44, label: "?", shifted: true)
        ],
        // Row 4: Navigation keys + Up Arrow + Forward Delete + Delete
        [
            .special("home", keyCode: 115, label: "home", name: "Home", weight: 1.45),
            .special("end", keyCode: 119, label: "end", name: "End", weight: 1.35),
            .special("pgup", keyCode: 116, label: "pg↑", name: "Page Up", weight: 1.35),
            .special("pgdn", keyCode: 121, label: "pg↓", name: "Page Down", weight: 1.35),
            .special("up", keyCode: 126, symbol: "arrow.up", name: "Up Arrow", weight: 1.35, repeats: true, controlTone: false),
            .special("fwd-del", keyCode: 117, symbol: "delete.right", name: "Forward Delete", weight: 1.45, repeats: true),
            .special("sym-del", keyCode: 51, symbol: "delete.left", name: "Delete", weight: 1.80, repeats: true)
        ],
        // Row 5: Modifiers + Left/Down/Right Arrows + Return (inverted-T arrows)
        [
            .special("sym-esc", keyCode: 53, label: "esc", name: "Escape", weight: 1.25),
            .modifier("sym-ctrl", flag: .control, label: "⌃", name: "Control", weight: 1.05),
            .modifier("sym-opt", flag: .option, label: "⌥", name: "Option", weight: 1.05),
            .modifier("sym-cmd", flag: .command, label: "⌘", name: "Command", weight: 1.15),
            .special("left", keyCode: 123, symbol: "arrow.left", name: "Left Arrow", weight: 1.25, repeats: true, controlTone: false),
            .special("down", keyCode: 125, symbol: "arrow.down", name: "Down Arrow", weight: 1.25, repeats: true, controlTone: false),
            .special("right", keyCode: 124, symbol: "arrow.right", name: "Right Arrow", weight: 1.25, repeats: true, controlTone: false),
            .special("sym-return", keyCode: 36, label: "return", name: "Return", weight: 1.85)
        ]
    ]

    static let fnRows: [[ControlMacKeySpec]] = [
        [
            .special("f1", keyCode: 122, label: "F1", name: "F1", weight: 1, controlTone: false),
            .special("f2", keyCode: 120, label: "F2", name: "F2", weight: 1, controlTone: false),
            .special("f3", keyCode: 99, label: "F3", name: "F3", weight: 1, controlTone: false),
            .special("f4", keyCode: 118, label: "F4", name: "F4", weight: 1, controlTone: false),
            .special("f5", keyCode: 96, label: "F5", name: "F5", weight: 1, controlTone: false),
            .special("f6", keyCode: 97, label: "F6", name: "F6", weight: 1, controlTone: false)
        ],
        [
            .special("f7", keyCode: 98, label: "F7", name: "F7", weight: 1, controlTone: false),
            .special("f8", keyCode: 100, label: "F8", name: "F8", weight: 1, controlTone: false),
            .special("f9", keyCode: 101, label: "F9", name: "F9", weight: 1, controlTone: false),
            .special("f10", keyCode: 109, label: "F10", name: "F10", weight: 1, controlTone: false),
            .special("f11", keyCode: 103, label: "F11", name: "F11", weight: 1, controlTone: false),
            .special("f12", keyCode: 111, label: "F12", name: "F12", weight: 1, controlTone: false)
        ],
        [
            .special("fn-tab", keyCode: 48, symbol: "arrow.right.to.line", name: "Tab", weight: 1),
            .special("fn-home", keyCode: 115, label: "home", name: "Home", weight: 1),
            .special("fn-end", keyCode: 119, label: "end", name: "End", weight: 1),
            .special("fn-pgup", keyCode: 116, label: "pg↑", name: "Page Up", weight: 1),
            .special("fn-pgdn", keyCode: 121, label: "pg↓", name: "Page Down", weight: 1),
            .special("fn-fwddel", keyCode: 117, symbol: "delete.right", name: "Forward Delete", weight: 1, repeats: true)
        ],
        [
            .modifier("fn-shift", flag: .shift, symbol: "shift", activeSymbol: "shift.fill", name: "Shift", weight: 1.35),
            .special("fn-left", keyCode: 123, symbol: "arrow.left", name: "Left Arrow", weight: 1.15, repeats: true, controlTone: false),
            .special("fn-up", keyCode: 126, symbol: "arrow.up", name: "Up Arrow", weight: 1.15, repeats: true, controlTone: false),
            .special("fn-down", keyCode: 125, symbol: "arrow.down", name: "Down Arrow", weight: 1.15, repeats: true, controlTone: false),
            .special("fn-right", keyCode: 124, symbol: "arrow.right", name: "Right Arrow", weight: 1.15, repeats: true, controlTone: false),
            .special("fn-del", keyCode: 51, symbol: "delete.left", name: "Delete", weight: 1.55, repeats: true)
        ],
        [
            .special("fn-esc", keyCode: 53, label: "esc", name: "Escape", weight: 1.35),
            .modifier("fn-ctrl", flag: .control, label: "⌃", name: "Control", weight: 1.10),
            .modifier("fn-opt", flag: .option, label: "⌥", name: "Option", weight: 1.10),
            .modifier("fn-cmd", flag: .command, label: "⌘", name: "Command", weight: 1.30),
            .special("fn-space", keyCode: 49, label: "space", name: "Space", weight: 3.70, repeats: true, controlTone: false),
            .special("fn-return", keyCode: 36, label: "return", name: "Return", weight: 2.55)
        ]
    ]

    /// Maps lowercase ASCII characters to macOS virtual key codes so latched modifiers
    /// work cleanly even while typing from the native iOS system keyboard.
    /// Keys the iPhone keyboard doesn't have, shown under the composer.
    static let composerRow: [ControlMacKeySpec] = [
        .special("row-esc", keyCode: 53, label: "esc", name: "Escape", weight: 1.15),
        .special("row-tab", keyCode: 48, label: "tab", name: "Tab", weight: 1.15),
        .modifier("row-ctrl", flag: .control, label: "⌃", name: "Control", weight: 1),
        .modifier("row-opt", flag: .option, label: "⌥", name: "Option", weight: 1),
        .modifier("row-cmd", flag: .command, label: "⌘", name: "Command", weight: 1),
        .special("row-delete", keyCode: 51, symbol: "delete.left", name: "Delete on Mac", weight: 1, repeats: true),
        .special("row-left", keyCode: 123, symbol: "arrow.left", name: "Left Arrow", weight: 1, repeats: true, controlTone: false),
        .special("row-up", keyCode: 126, symbol: "arrow.up", name: "Up Arrow", weight: 1, repeats: true, controlTone: false),
        .special("row-down", keyCode: 125, symbol: "arrow.down", name: "Down Arrow", weight: 1, repeats: true, controlTone: false),
        .special("row-right", keyCode: 124, symbol: "arrow.right", name: "Right Arrow", weight: 1, repeats: true, controlTone: false)
    ]

    static let ansiCharacterKeyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
        "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
        "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, " ": 49, "`": 50
    ]
}

// MARK: - Modifier Latch State

/// Encapsulates one-shot vs. double-tap-locked modifier keys and Caps Lock.
struct ControlModifierLatchState: Equatable {
    var oneShot: KeyboardModifierFlags = []
    var locked: KeyboardModifierFlags = []
    var capsLock: Bool = false
    private var lastTapTimestamps: [Int: TimeInterval] = [:]

    var activeModifiers: KeyboardModifierFlags {
        oneShot.union(locked)
    }

    func isActive(_ flag: KeyboardModifierFlags) -> Bool {
        activeModifiers.contains(flag)
    }

    func isLocked(_ flag: KeyboardModifierFlags) -> Bool {
        locked.contains(flag)
    }

    mutating func tapModifier(_ flag: KeyboardModifierFlags, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let key = flag.rawValue
        let last = lastTapTimestamps[key] ?? -10
        lastTapTimestamps[key] = now

        if locked.contains(flag) {
            locked.remove(flag)
            oneShot.remove(flag)
        } else if oneShot.contains(flag) {
            if now - last <= 0.35 {
                oneShot.remove(flag)
                locked.insert(flag)
            } else {
                oneShot.remove(flag)
            }
        } else {
            oneShot.insert(flag)
        }
    }

    mutating func toggleCapsLock() {
        capsLock.toggle()
    }

    /// Computes the final modifier mask for a key press and consumes one-shot latches.
    mutating func consumeModifiers(forKeyIsLetter isLetter: Bool, implicitShift: Bool = false) -> KeyboardModifierFlags {
        var combined = activeModifiers
        if implicitShift {
            combined.insert(.shift)
        }
        if capsLock && isLetter && combined.intersection([.command, .control, .option]).isEmpty {
            if combined.contains(.shift) {
                combined.remove(.shift)
            } else {
                combined.insert(.shift)
            }
        }
        oneShot = []
        return combined
    }

    mutating func clearAll() {
        oneShot = []
        locked = []
        capsLock = false
    }
}

// MARK: - Optical Glass Helper

private func controlLiquidGlassRim(alpha: Double) -> LinearGradient {
    LinearGradient(
        colors: [
            Color.white.opacity(alpha),
            Color.white.opacity(alpha * 0.20),
            Color.white.opacity(alpha * 0.48)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

// MARK: - Unified Control Input Deck View

/// Vamp Control's unified Mac Keyboard + Trackpad input deck.
///
/// Supports three selectable keyboard themes (defaulting to **Vamp Studio**, plus
/// **Liquid Glass** and **Space Black** configurable in Settings and the deck gear menu):
/// - Top utility bar with layer picker (`ABC ⌄`), iOS keyboard globe (`🌐`), options menu (`⚙️`),
///   horizontally scrollable Mac shortcuts (`⌃C`, `⌘C`, `⌘V`, `⌘Z`, …), voice dictation (`🎙`),
///   and a 1-tap Trackpad ↔ Keyboard switcher.
/// - Seamless surface switching between the 5-row dual-legend Mac keyboard, a relative
///   multi-touch trackpad surface, and a composer on the native iOS keyboard.
/// - Supports both `.sheet` (regular iPhone/iPad with tap- or swipe-to-dismiss grabber) and
///   `.duoPane` (full lower or trailing half on a half-folded iPhone Duo).
struct ControlInputDeckView<LeadingBarContent: View>: View {
    @Binding var mode: ControlDeckSurfaceMode
    /// Owned by the session, so an unsent draft survives a trip to the trackpad or a closed deck.
    @Binding var draft: String
    let macName: String
    /// Stable per-host key (fingerprint/address/ID). The composer's Code-mode preference
    /// is stored per host; keying by display name let two Macs called "Mac" collide.
    var hostIdentifier: String? = nil
    var style: ControlDeckLayoutStyle = .sheet
    var isInputEnabled: Bool = true
    var isCompactHeight: Bool = false
    /// Safe-area space at the sides and bottom of the composer bar, whose surface runs edge to edge.
    var composerBarInsets = EdgeInsets()
    var maxSheetHeight: CGFloat? = nil
    var isDictating: Bool = false
    var trackpadSensitivity: Double = 1.0
    var appliesFullTrackpadAcceleration: Bool = true
    var preferredTrackpadHeight: CGFloat? = nil
    var onSendKey: (UInt16, KeyboardModifierFlags) -> Void
    var onSendText: (String) -> Void
    var onPasteClipboard: (() -> Void)? = nil
    var onToggleDictation: (() -> Void)? = nil
    var onTrackpadMove: (Double, Double) -> Void
    var onTrackpadLeftClick: () -> Void
    var onTrackpadDoubleClick: () -> Void
    var onTrackpadRightClick: () -> Void
    var onTrackpadMiddleClick: () -> Void
    var onTrackpadScroll: (Double, Double) -> Void
    var onTrackpadDragStart: () -> Void
    var onTrackpadDragEnd: () -> Void
    var onDragOffsetChanged: ((CGFloat) -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    @ViewBuilder var leadingBarContent: () -> LeadingBarContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage(ControlKeyboardTheme.storageKey) private var pickedTheme = ControlKeyboardTheme.vampStudio
    @Environment(\.isPaper) private var isPaper
    private var keyboardTheme: ControlKeyboardTheme { isPaper ? .paper : pickedTheme }
    @AppStorage(ControlTrackpadSpeed.storageKey) private var trackpadSpeed = ControlTrackpadSpeed.normal
    @State private var layer: ControlMacKeyboardLayer = .abc
    @State private var modifierState: ControlModifierLatchState
    @State private var dragOffsetY: CGFloat = 0
    @State private var isDraggingDeck: Bool = false
    // Typing echo: characters sent to the Mac while the deck covers the desktop.
    @State private var typedEcho: String = ""
    @State private var showsMacKeys = false
    @State private var deckWidth: CGFloat = 0
    @State private var echoExpiryTask: Task<Void, Never>?
    @State private var composerFeedback: String?
    @State private var isCodeComposerMode: Bool = false
    @State private var measuredComposerBarHeight: CGFloat = 0
    @State private var observedKeyboardHeight: CGFloat = 0

    private var codeModeDefaultsKey: String {
        if let hostIdentifier, !hostIdentifier.isEmpty {
            return "control.composer.codeMode.host.\(hostIdentifier.lowercased())"
        }
        return "control.composer.codeMode.\(macName.lowercased())"
    }

    static func estimatedSheetHeight(
        mode: ControlDeckSurfaceMode,
        isCompactHeight: Bool,
        preferredTrackpadHeight: CGFloat? = nil,
        maxSheetHeight: CGFloat? = nil
    ) -> CGFloat {
        let baseRowHeight: CGFloat = isCompactHeight ? 32 : 40
        let rowHeight: CGFloat = {
            guard let maxSheetHeight else { return baseRowHeight }
            let computed = ((maxSheetHeight - 86) - 26) / 5
            return min(baseRowHeight, max(26, computed.rounded(.down)))
        }()
        let keyboardWell: CGFloat = rowHeight * 5 + 4 * 4 + 10
        // Keyboard modes also carry the typing-echo strip (24pt strip + 4pt spacing)
        // so the remote typing area stays visible while the deck is open.
        let echoStrip: CGFloat = (mode == .keyboard || mode == .keyboardAndTrackpad) ? 28 : 0
        let wellHeight: CGFloat
        switch mode {
        case .systemKeyboard:
            // Leaves room for the Mac keys row or a longer draft, so the Mac's picture never moves.
            return 104
        case .trackpad:
            let raw = preferredTrackpadHeight ?? keyboardWell
            wellHeight = maxSheetHeight.map { min(raw, max(120, $0 - 86)) } ?? raw
        case .keyboard:
            wellHeight = keyboardWell + echoStrip
        case .keyboardAndTrackpad:
            let padHeight: CGFloat = isCompactHeight ? 84 : 114
            let raw = keyboardWell + echoStrip + padHeight + 6
            wellHeight = maxSheetHeight.map { min(raw, max(keyboardWell + 72, $0 - 86)) } ?? raw
        }
        // grabber (20) + utility bar (38) + spacing + vertical padding = 86
        return wellHeight + 86
    }

    init(
        mode: Binding<ControlDeckSurfaceMode>,
        draft: Binding<String>,
        macName: String,
        hostIdentifier: String? = nil,
        style: ControlDeckLayoutStyle = .sheet,
        isInputEnabled: Bool = true,
        isCompactHeight: Bool = false,
        composerBarInsets: EdgeInsets = EdgeInsets(),
        maxSheetHeight: CGFloat? = nil,
        isDictating: Bool = false,
        trackpadSensitivity: Double = 1.0,
        appliesFullTrackpadAcceleration: Bool = true,
        preferredTrackpadHeight: CGFloat? = nil,
        initialLatchedModifiers: KeyboardModifierFlags = [],
        onSendKey: @escaping (UInt16, KeyboardModifierFlags) -> Void,
        onSendText: @escaping (String) -> Void,
        onPasteClipboard: (() -> Void)? = nil,
        onToggleDictation: (() -> Void)? = nil,
        onTrackpadMove: @escaping (Double, Double) -> Void,
        onTrackpadLeftClick: @escaping () -> Void,
        onTrackpadDoubleClick: @escaping () -> Void,
        onTrackpadRightClick: @escaping () -> Void,
        onTrackpadMiddleClick: @escaping () -> Void,
        onTrackpadScroll: @escaping (Double, Double) -> Void,
        onTrackpadDragStart: @escaping () -> Void,
        onTrackpadDragEnd: @escaping () -> Void,
        onDragOffsetChanged: ((CGFloat) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder leadingBarContent: @escaping () -> LeadingBarContent
    ) {
        self._mode = mode
        self._draft = draft
        self.macName = macName
        self.hostIdentifier = hostIdentifier
        self.style = style
        self.isInputEnabled = isInputEnabled
        self.isCompactHeight = isCompactHeight
        self.composerBarInsets = composerBarInsets
        self.maxSheetHeight = maxSheetHeight
        self.isDictating = isDictating
        self.trackpadSensitivity = trackpadSensitivity
        self.appliesFullTrackpadAcceleration = appliesFullTrackpadAcceleration
        self.preferredTrackpadHeight = preferredTrackpadHeight
        self.onSendKey = onSendKey
        self.onSendText = onSendText
        self.onPasteClipboard = onPasteClipboard
        self.onToggleDictation = onToggleDictation
        self.onTrackpadMove = onTrackpadMove
        self.onTrackpadLeftClick = onTrackpadLeftClick
        self.onTrackpadDoubleClick = onTrackpadDoubleClick
        self.onTrackpadRightClick = onTrackpadRightClick
        self.onTrackpadMiddleClick = onTrackpadMiddleClick
        self.onTrackpadScroll = onTrackpadScroll
        self.onTrackpadDragStart = onTrackpadDragStart
        self.onTrackpadDragEnd = onTrackpadDragEnd
        self.onDragOffsetChanged = onDragOffsetChanged
        self.onDismiss = onDismiss
        self.leadingBarContent = leadingBarContent
        var initial = ControlModifierLatchState()
        initial.oneShot = initialLatchedModifiers
        self._modifierState = State(initialValue: initial)
    }

    private var outerCornerRadius: CGFloat {
        if style == .duoPane { return 22 }
        switch keyboardTheme {
        case .vampStudio, .paper: return 26
        case .liquidGlass: return 28
        case .spaceBlack: return 24
        }
    }

    private var keyRowHeight: CGFloat {
        let base: CGFloat = isCompactHeight ? 32 : 40
        guard let maxSheetHeight else { return base }
        let computed = ((maxSheetHeight - 86) - 26) / 5
        return min(base, max(26, computed.rounded(.down)))
    }

    /// The typing-echo strip shows the characters sent to the Mac while the deck covers
    /// the desktop. Mac key modes only; the composer already shows what you write.
    private var showsTypingEcho: Bool {
        mode == .keyboard || mode == .keyboardAndTrackpad
    }

    var body: some View {
        Group {
            if mode == .systemKeyboard {
                composerBar
            } else {
                card
            }
        }
        .offset(y: dragOffsetY)
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.90), value: mode)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: layer)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: keyboardTheme)
        .onChange(of: mode) { _, mode in
            // The last keyboard picked is the one the Keyboard button opens next time.
            guard mode == .keyboard || mode == .systemKeyboard else { return }
            UserDefaults.standard.set(mode == .keyboard, forKey: ControlDeckSurfaceMode.prefersMacKeysKey)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { modifierState.clearAll() }
        }
        .onChange(of: isInputEnabled) { _, enabled in
            if !enabled { modifierState.clearAll() }
        }
        .fontDesign(.default)
        .environment(\.colorScheme, isPaper ? .light : .dark)
    }

    private var card: some View {
        VStack(spacing: style == .duoPane ? 8 : 6) {
            if style == .sheet {
                ControlDeckGrabber(
                    theme: keyboardTheme,
                    onTapCollapse: onDismiss.map { dismiss in
                        {
                            guard !isDraggingDeck else { return }
                            dismiss()
                        }
                    }
                )
                .contentShape(Rectangle())
                .simultaneousGesture(dismissDragGesture)
            }

            utilityBar
                .simultaneousGesture(style == .sheet ? utilityBarDismissDragGesture : nil)

            innerWell
                .frame(maxWidth: .infinity)
                .frame(maxHeight: style == .duoPane ? .infinity : nil)
                .disabled(!isInputEnabled)
                .opacity(isInputEnabled ? 1 : 0.48)
        }
        .padding(.horizontal, style == .duoPane ? 8 : 9)
        .padding(.top, style == .duoPane ? 8 : 6)
        .padding(.bottom, style == .duoPane ? 8 : 10)
        .frame(maxWidth: .infinity, maxHeight: style == .duoPane ? .infinity : nil, alignment: .top)
        .background {
            ControlDeckSurfaceBackground(
                theme: keyboardTheme,
                cornerRadius: outerCornerRadius,
                reduceTransparency: reduceTransparency
            )
        }
    }

    /// Write on the iPhone keyboard, with its autocorrect, suggestions and dictation, then send the
    /// finished text to the Mac's cursor. One row, sitting on the keyboard, so the Mac stays in view.
    private var composerBar: some View {
        // A narrow Duo pane also carries End and More, so there the buttons get their own row on top.
        let isOneRow = style == .sheet || deckWidth >= 520
        let layout = isOneRow
            ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 6))
            : AnyLayout(VStackLayout(spacing: 6))
        return VStack(spacing: 7) {
            if isOneRow, showsMacKeys { macKeyRow }
            layout {
                utilityBar
                    .fixedSize(horizontal: isOneRow, vertical: false)
                if !isOneRow, showsMacKeys { macKeyRow }
                ControlComposerField(
                    draft: $draft,
                    macName: macName,
                    theme: keyboardTheme,
                    maxLines: isCompactHeight ? 1 : 4,
                    isModifierLatched: !modifierState.activeModifiers.isEmpty,
                    isCodeMode: $isCodeComposerMode,
                    feedback: composerFeedback,
                    onLatchedInput: sendLatchedShortcut,
                    onSend: { latestText in sendDraft(override: latestText) }
                )
                .disabled(!isInputEnabled)
                .opacity(isInputEnabled ? 1 : 0.48)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredComposerBarHeight = $0 }
                .onAppear {
                    isCodeComposerMode = UserDefaults.standard.bool(forKey: codeModeDefaultsKey)
                }
                .onChange(of: macName) { _, _ in
                    isCodeComposerMode = UserDefaults.standard.bool(forKey: codeModeDefaultsKey)
                }
                .onChange(of: isCodeComposerMode) { _, enabled in
                    UserDefaults.standard.set(enabled, forKey: codeModeDefaultsKey)
                }
                .onChange(of: draft) { _, _ in
                    if composerFeedback != nil { composerFeedback = nil }
                }
                .background {
                    ControlKeyboardHeightObserver { height in
                        observedKeyboardHeight = height
                    }
                    .allowsHitTesting(false)
                }
                .onReceive(NotificationCenter.default.publisher(for: .controlComposerHardwareChord)) { note in
                    guard isInputEnabled,
                          let rawKeyCode = note.userInfo?["keyCode"] as? UInt16,
                          let rawMods = note.userInfo?["modifiers"] as? KeyboardModifierFlags.RawValue else { return }
                    onSendKey(rawKeyCode, KeyboardModifierFlags(rawValue: rawMods))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .padding(composerBarInsets)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { deckWidth = $0 }
        .background {
            ControlDeckSurfaceBackground(
                theme: keyboardTheme,
                cornerRadius: outerCornerRadius,
                reduceTransparency: reduceTransparency
            )
            // Runs on behind the keyboard, whose own top corners are round.
            .padding(.bottom, style == .sheet ? -80 : 0)
        }
        .frame(maxHeight: style == .duoPane ? .infinity : nil, alignment: .bottom)
        .simultaneousGesture(style == .sheet ? utilityBarDismissDragGesture : nil)
    }

    private var macKeyRow: some View {
        ControlMacKeyboardRow(
            keys: ControlMacKeyboardLayout.composerRow,
            isBottomRow: true,
            theme: keyboardTheme,
            keySpacing: 4.5,
            modifierState: modifierState,
            isShifted: false,
            isUpperLetters: false,
            onKeySpec: handleKeySpec
        )
        .frame(height: 42)
        .disabled(!isInputEnabled)
        .opacity(isInputEnabled ? 1 : 0.48)
        .transition(.opacity)
    }

    private var utilityBar: some View {
        ControlDeckUtilityBar(
            mode: $mode,
            layer: $layer,
            theme: isPaper ? .constant(.paper) : $pickedTheme,
            trackpadSpeed: $trackpadSpeed,
            showsMacKeys: $showsMacKeys,
            style: style,
            isInputEnabled: isInputEnabled,
            isDictating: isDictating,
            hasActiveModifiers: !modifierState.activeModifiers.isEmpty || modifierState.capsLock,
            onShortcut: { shortcut in
                guard isInputEnabled else { return }
                AppHaptics.selection()
                onSendKey(shortcut.keyCode, shortcut.modifiers)
            },
            onClearModifiers: {
                AppHaptics.selection()
                modifierState.clearAll()
            },
            onPasteClipboard: onPasteClipboard,
            onToggleDictation: onToggleDictation,
            onDismiss: onDismiss,
            leadingContent: leadingBarContent
        )
    }

    @ViewBuilder
    private var innerWell: some View {
        let keyboardWellHeight: CGFloat = keyRowHeight * 5 + 4 * 4 + 10
        let echoStripHeight: CGFloat = showsTypingEcho ? 28 : 0
        let sheetWellHeight: CGFloat = {
            switch mode {
            case .trackpad, .systemKeyboard:
                let raw = preferredTrackpadHeight ?? keyboardWellHeight
                return maxSheetHeight.map { min(raw, max(120, $0 - 86)) } ?? raw
            case .keyboard:
                return keyboardWellHeight + echoStripHeight
            case .keyboardAndTrackpad:
                let padHeight: CGFloat = isCompactHeight ? 84 : 114
                let raw = keyboardWellHeight + echoStripHeight + padHeight + 6
                return maxSheetHeight.map { min(raw, max(keyboardWellHeight + 72, $0 - 86)) } ?? raw
            }
        }()

        // IMPORTANT: innerWellBackdrop MUST live in .background (never as a sibling inside ZStack),
        // because SwiftUI Shapes expand greedily to fill all remaining vertical space when unconstrained.
        VStack(spacing: 0) {
            if showsTypingEcho {
                ControlDeckTypingEcho(text: typedEcho)
                    .frame(height: 24)
                    .padding(.bottom, 4)
                    .transition(.opacity)
                    .padding(.horizontal, 2)
            }
            Group {
            switch mode {
            case .keyboard:
                ControlMacKeyboardGrid(
                    layer: layer,
                    theme: keyboardTheme,
                    modifierState: modifierState,
                    onKeySpec: handleKeySpec
                )
                .padding(keyboardGridPadding)
                .transition(.opacity)

            case .keyboardAndTrackpad:
                VStack(spacing: 6) {
                    ControlMacKeyboardGrid(
                        layer: layer,
                        theme: keyboardTheme,
                        modifierState: modifierState,
                        onKeySpec: handleKeySpec
                    )
                    .padding(EdgeInsets(
                        top: keyboardGridPadding.top,
                        leading: keyboardGridPadding.leading,
                        bottom: 0,
                        trailing: keyboardGridPadding.trailing
                    ))

                    ControlDeckTrackpadWell(
                        theme: keyboardTheme,
                        sensitivity: trackpadSensitivity * trackpadSpeed.multiplier,
                        appliesFullAcceleration: appliesFullTrackpadAcceleration,
                        isCompact: true,
                        fillsHeight: true,
                        fixedHeight: nil,
                        onMoveDelta: onTrackpadMove,
                        onLeftClick: onTrackpadLeftClick,
                        onDoubleClick: onTrackpadDoubleClick,
                        onRightClick: onTrackpadRightClick,
                        onMiddleClick: onTrackpadMiddleClick,
                        onScroll: onTrackpadScroll,
                        onDragStart: onTrackpadDragStart,
                        onDragEnd: onTrackpadDragEnd,
                        onThreeFingerSwipe: { direction in
                            AppHaptics.selection()
                            let keyCode: UInt16 = switch direction {
                            case .up: 126
                            case .down: 125
                            case .left: 124
                            case .right: 123
                            default: 126
                            }
                            onSendKey(keyCode, [.control])
                        }
                    )
                    .frame(minHeight: style == .duoPane ? 96 : 76)
                    .clipShape(RoundedRectangle(cornerRadius: trackpadCornerRadius, style: .continuous))
                    .padding(EdgeInsets(
                        top: 0,
                        leading: keyboardGridPadding.leading,
                        bottom: keyboardGridPadding.bottom,
                        trailing: keyboardGridPadding.trailing
                    ))
                }
                .transition(.opacity)

            case .trackpad:
                ControlDeckTrackpadWell(
                    theme: keyboardTheme,
                    sensitivity: trackpadSensitivity * trackpadSpeed.multiplier,
                    appliesFullAcceleration: appliesFullTrackpadAcceleration,
                    isCompact: isCompactHeight && style == .sheet,
                    fillsHeight: true,
                    fixedHeight: nil,
                    onMoveDelta: onTrackpadMove,
                    onLeftClick: onTrackpadLeftClick,
                    onDoubleClick: onTrackpadDoubleClick,
                    onRightClick: onTrackpadRightClick,
                    onMiddleClick: onTrackpadMiddleClick,
                    onScroll: onTrackpadScroll,
                    onDragStart: onTrackpadDragStart,
                    onDragEnd: onTrackpadDragEnd,
                    onThreeFingerSwipe: { direction in
                        AppHaptics.selection()
                        let keyCode: UInt16 = switch direction {
                        case .up: 126     // Mission Control (⌃↑)
                        case .down: 125   // App Exposé (⌃↓)
                        case .left: 124   // Next Desktop (⌃→)
                        case .right: 123  // Previous Desktop (⌃←)
                        default: 126
                        }
                        onSendKey(keyCode, [.control])
                    }
                )
                .clipShape(RoundedRectangle(cornerRadius: trackpadCornerRadius, style: .continuous))
                .padding(keyboardTheme == .spaceBlack ? 4 : 0)
                .transition(.opacity)

            case .systemKeyboard:
                EmptyView() // drawn by `composerBar`
            }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: style == .duoPane ? nil : sheetWellHeight)
        .frame(
            minHeight: style == .duoPane ? 180 : sheetWellHeight,
            maxHeight: style == .duoPane ? .infinity : sheetWellHeight
        )
        .background { innerWellBackdrop }
    }

    private var keyboardGridPadding: EdgeInsets {
        switch keyboardTheme {
        case .vampStudio, .paper:
            return EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        case .liquidGlass:
            return EdgeInsets(top: 2, leading: 1, bottom: 2, trailing: 1)
        case .spaceBlack:
            return EdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5)
        }
    }

    private var trackpadCornerRadius: CGFloat {
        switch keyboardTheme {
        case .vampStudio, .liquidGlass, .paper: 18
        case .spaceBlack: 11
        }
    }

    @ViewBuilder
    private var innerWellBackdrop: some View {
        switch keyboardTheme {
        case .paper:
            // The trackpad draws its own outline.
            EmptyView()

        case .vampStudio:
            // Sculpted Vamp Studio keycaps sit cleanly on the matte deck with NO wireframe box.
            // The trackpad gets a subtle architectural recessed well.
            if mode != .keyboard && mode != .keyboardAndTrackpad {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ControlDesign.chrome.opacity(reduceTransparency ? 0.06 : 0.038))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(ControlDesign.chrome.opacity(0.10), lineWidth: 0.7)
                    }
            }

        case .liquidGlass:
            // Clear optical glass keycaps float cleanly on the refractive deck with NO inner box.
            // The trackpad gets a matching clear-glass inner plate.
            if mode != .keyboard && mode != .keyboardAndTrackpad {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [ControlDesign.chrome.opacity(0.065), ControlDesign.chrome.opacity(0.025)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(controlLiquidGlassRim(alpha: 0.26), lineWidth: 0.75)
                    }
            }

        case .spaceBlack:
            // Deep recessed anodized black MacBook key / trackpad well.
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.025, green: 0.027, blue: 0.032))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(ControlDesign.chrome.opacity(0.07), lineWidth: 0.6)
                }
        }
    }

    private var dismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .local)
            .onChanged { value in
                guard style == .sheet, onDismiss != nil else { return }
                isDraggingDeck = true
                let dy = value.translation.height
                if dy >= 0 {
                    dragOffsetY = dy
                    onDragOffsetChanged?(dy)
                } else {
                    // Soft upward rubber-banding instead of a hard brick wall.
                    let overshoot = -dy
                    dragOffsetY = -((overshoot * 90 * 0.55) / (90 + 0.55 * overshoot))
                    onDragOffsetChanged?(0)
                }
            }
            .onEnded { value in
                defer {
                    DispatchQueue.main.async { isDraggingDeck = false }
                }
                guard style == .sheet, let onDismiss else {
                    dragOffsetY = 0
                    onDragOffsetChanged?(0)
                    return
                }
                let projected = value.predictedEndTranslation.height
                if value.translation.height > 64 || projected > 110 {
                    AppHaptics.selection()
                    onDismiss()
                } else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.88)) {
                        dragOffsetY = 0
                        onDragOffsetChanged?(0)
                    }
                }
            }
    }

    /// Vertical-dominant downward drag on the utility bar so horizontal shortcut scrolling never fights dismiss.
    private var utilityBarDismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .local)
            .onChanged { value in
                guard style == .sheet, onDismiss != nil else { return }
                let dx = abs(value.translation.width)
                let dy = value.translation.height
                guard dragOffsetY > 0 || (dy > 8 && dy > dx * 1.35) else { return }
                let clamped = max(0, dy)
                dragOffsetY = clamped
                onDragOffsetChanged?(clamped)
            }
            .onEnded { value in
                guard dragOffsetY > 0 else { return }
                guard style == .sheet, let onDismiss else {
                    dragOffsetY = 0
                    onDragOffsetChanged?(0)
                    return
                }
                let projected = value.predictedEndTranslation.height
                if value.translation.height > 64 || projected > 110 {
                    AppHaptics.selection()
                    onDismiss()
                } else {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.88)) {
                        dragOffsetY = 0
                        onDragOffsetChanged?(0)
                    }
                }
            }
    }

    private func handleKeySpec(_ spec: ControlMacKeySpec) {
        guard isInputEnabled else { return }
        switch spec.kind {
        case .capsLock:
            modifierState.toggleCapsLock()

        case .modifier(let flag, _, _, _, _):
            modifierState.tapModifier(flag)

        case .character(let keyCode, let primary, let secondary, let isLetter):
            let mods = modifierState.consumeModifiers(forKeyIsLetter: isLetter)
            onSendKey(keyCode, mods)
            // Typing echo: record plain and shift-only characters so the remote
            // typing area stays readable while the deck covers the desktop.
            if mods.subtracting(.shift).isEmpty {
                if isLetter {
                    appendEcho(mods.contains(.shift) ? primary.uppercased() : primary)
                } else if mods.contains(.shift), let secondary {
                    appendEcho(secondary)
                } else {
                    appendEcho(primary)
                }
            }

        case .directSymbol(let keyCode, let label, let shifted):
            let mods = modifierState.consumeModifiers(forKeyIsLetter: false, implicitShift: shifted)
            onSendKey(keyCode, mods)
            appendEcho(label)

        case .special(let keyCode, _, _, _, _):
            let mods = modifierState.consumeModifiers(forKeyIsLetter: false)
            onSendKey(keyCode, mods)
            recordSpecialEcho(keyCode)
        }
    }

    /// With a Mac modifier latched, the next key on the iPhone keyboard goes to the Mac as a
    /// shortcut (⌘ then B) instead of into the draft. An empty string is the delete key.
    private func sendLatchedShortcut(_ text: String) -> Bool {
        guard isInputEnabled, !modifierState.activeModifiers.isEmpty else { return false }
        let keyCode: UInt16?
        switch text {
        case "": keyCode = 51
        case "\n": keyCode = 36
        default:
            keyCode = text.count == 1
                ? text.lowercased().first.flatMap { ControlMacKeyboardLayout.ansiCharacterKeyCodes[$0] }
                : nil
        }
        guard let keyCode else { return false }
        onSendKey(keyCode, modifierState.consumeModifiers(forKeyIsLetter: false))
        return true
    }

    /// Types the draft at the Mac's cursor. Kept as a draft while the Mac can't take input or
    /// when it contained only unsupported control characters.
    private func sendDraft(override: String? = nil) {
        let payload = override ?? draft
        guard isInputEnabled, !payload.isEmpty else { return }
        switch ComposedDraft.prepare(payload) {
        case .empty:
            return
        case .emptyAfterStripping:
            composerFeedback = String(localized: "Only unsupported control characters were entered, so nothing was sent.")
            UIAccessibility.post(notification: .announcement, argument: composerFeedback!)
            return
        case .ready(let steps, let stripped):
            AppHaptics.impact(.light)
            for step in steps {
                if let step { onSendText(step) } else { onSendKey(36, []) }
            }
            draft = ""
            if stripped > 0 {
                composerFeedback = String(localized: "Sent (\(stripped) unsupported control character\(stripped == 1 ? "" : "s") removed).")
            } else {
                composerFeedback = nil
            }
        }
    }

    // MARK: Typing Echo

    private func recordSpecialEcho(_ keyCode: UInt16) {
        switch keyCode {
        case 51: deleteEchoCharacter()      // Delete
        case 36: clearEcho()                // Return
        case 49: appendEcho(" ")            // Space
        default: break
        }
    }

    private func appendEcho(_ text: String) {
        guard !text.isEmpty else { return }
        typedEcho = String((typedEcho + text).suffix(400))
        scheduleEchoExpiry()
    }

    private func deleteEchoCharacter() {
        guard !typedEcho.isEmpty else { return }
        typedEcho.removeLast()
        scheduleEchoExpiry()
    }

    private func clearEcho() {
        echoExpiryTask?.cancel()
        echoExpiryTask = nil
        typedEcho = ""
    }

    /// The echo fades after a few idle seconds — stale text reads like the Mac didn't get it.
    private func scheduleEchoExpiry() {
        echoExpiryTask?.cancel()
        echoExpiryTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            typedEcho = ""
        }
    }
}

extension ControlInputDeckView where LeadingBarContent == EmptyView {
    init(
        mode: Binding<ControlDeckSurfaceMode>,
        draft: Binding<String>,
        macName: String,
        hostIdentifier: String? = nil,
        style: ControlDeckLayoutStyle = .sheet,
        isInputEnabled: Bool = true,
        isCompactHeight: Bool = false,
        isDictating: Bool = false,
        trackpadSensitivity: Double = 1.0,
        onSendKey: @escaping (UInt16, KeyboardModifierFlags) -> Void,
        onSendText: @escaping (String) -> Void,
        onPasteClipboard: (() -> Void)? = nil,
        onToggleDictation: (() -> Void)? = nil,
        onTrackpadMove: @escaping (Double, Double) -> Void,
        onTrackpadLeftClick: @escaping () -> Void,
        onTrackpadDoubleClick: @escaping () -> Void,
        onTrackpadRightClick: @escaping () -> Void,
        onTrackpadMiddleClick: @escaping () -> Void,
        onTrackpadScroll: @escaping (Double, Double) -> Void,
        onTrackpadDragStart: @escaping () -> Void,
        onTrackpadDragEnd: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            mode: mode,
            draft: draft,
            macName: macName,
            hostIdentifier: hostIdentifier,
            style: style,
            isInputEnabled: isInputEnabled,
            isCompactHeight: isCompactHeight,
            isDictating: isDictating,
            trackpadSensitivity: trackpadSensitivity,
            onSendKey: onSendKey,
            onSendText: onSendText,
            onPasteClipboard: onPasteClipboard,
            onToggleDictation: onToggleDictation,
            onTrackpadMove: onTrackpadMove,
            onTrackpadLeftClick: onTrackpadLeftClick,
            onTrackpadDoubleClick: onTrackpadDoubleClick,
            onTrackpadRightClick: onTrackpadRightClick,
            onTrackpadMiddleClick: onTrackpadMiddleClick,
            onTrackpadScroll: onTrackpadScroll,
            onTrackpadDragStart: onTrackpadDragStart,
            onTrackpadDragEnd: onTrackpadDragEnd,
            onDismiss: onDismiss,
            leadingBarContent: { EmptyView() }
        )
    }
}

// MARK: - Typing Echo Strip

/// Slim mono strip above the keyboard well showing the characters sent to the Mac while
/// the deck covers the desktop — the remote typing area stays readable even when the keys
/// hide it. Same glass language as the utility bar: white-alpha capsule, mono caps label,
/// Vamp-crimson block caret that blinks while the strip is live and fades after idle.
private struct ControlDeckTypingEcho: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Text("TYPING")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .tracking(1.2)
                .foregroundStyle(ControlDesign.chrome.opacity(0.42))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    Text(text.isEmpty ? " " : text)
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                    if text.isEmpty || reduceMotion {
                        // Pause the periodic TimelineView while idle or when Reduce Motion is enabled.
                        Text("▌")
                            .font(.system(size: 13, weight: .regular, design: .monospaced))
                            .foregroundStyle(ControlDesign.primary.opacity(0.45))
                    } else {
                        TimelineView(.periodic(from: .now, by: 0.55)) { context in
                            Text("▌")
                                .font(.system(size: 13, weight: .regular, design: .monospaced))
                                .foregroundStyle(
                                    ControlDesign.primary.opacity(
                                        Int(context.date.timeIntervalSince1970 / 0.55).isMultiple(of: 2) ? 0.90 : 0.18
                                    )
                                )
                        }
                    }
                }
                .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(ControlDesign.chrome.opacity(0.055))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ControlDesign.chrome.opacity(0.10), lineWidth: 0.6)
                }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text.isEmpty ? "Typing echo, empty" : "Typed so far: \(text)")
    }
}

// MARK: - Outer Deck Surface Background & Grabber

private struct ControlDeckSurfaceBackground: View {
    let theme: ControlKeyboardTheme
    let cornerRadius: CGFloat
    let reduceTransparency: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        switch theme {
        case .vampStudio:
            ZStack {
                shape.fill(Color(red: 0.075, green: 0.078, blue: 0.090))
                shape.strokeBorder(
                    LinearGradient(
                        colors: [ControlDesign.chrome.opacity(0.18), ControlDesign.chrome.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
            }
            .shadow(color: .black.opacity(0.50), radius: 22, y: -4)

        case .liquidGlass:
            ZStack {
                if reduceTransparency {
                    shape.fill(Color(red: 0.11, green: 0.115, blue: 0.135))
                } else {
                    #if os(iOS) && compiler(>=6.2)
                    if #available(iOS 26, *) {
                        GeometryReader { proxy in
                            Color.clear
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .glassEffect(.clear, in: .rect(cornerRadius: cornerRadius))
                        }
                        .allowsHitTesting(false)
                    } else {
                        shape.fill(.ultraThinMaterial)
                    }
                    #else
                    shape.fill(.ultraThinMaterial)
                    #endif

                    // Subtle dark optical backing + Vamp crimson/cool ambient refraction so legends stay legible over bright Mac windows
                    ZStack {
                        RadialGradient(
                            colors: [ControlDesign.primary.opacity(0.20), .clear],
                            center: .bottomLeading,
                            startRadius: 10,
                            endRadius: 240
                        )
                        RadialGradient(
                            colors: [ControlDesign.chrome.opacity(0.08), .clear],
                            center: .topTrailing,
                            startRadius: 5,
                            endRadius: 200
                        )
                        Color.black.opacity(0.38)
                    }
                    .clipShape(shape)
                }

                shape.strokeBorder(controlLiquidGlassRim(alpha: 0.36), lineWidth: 0.9)
            }
            .shadow(color: .black.opacity(0.52), radius: 22, y: -4)

        case .spaceBlack:
            ZStack {
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.095, green: 0.098, blue: 0.108),
                            Color(red: 0.065, green: 0.068, blue: 0.075)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                shape.strokeBorder(ControlDesign.chrome.opacity(0.12), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.55), radius: 22, y: -4)

        case .paper:
            shape.fill(ControlPaper.sheet).overlay { shape.strokeBorder(ControlPaper.ink, lineWidth: 1) }
        }
    }
}

private struct ControlDeckGrabber: View {
    let theme: ControlKeyboardTheme
    let onTapCollapse: (() -> Void)?

    var body: some View {
        Button {
            AppHaptics.selection()
            onTapCollapse?()
        } label: {
            Capsule()
                .fill(ControlDesign.chrome.opacity(theme == .liquidGlass ? 0.34 : 0.26))
                .frame(width: 36, height: 3.5)
                .frame(maxWidth: .infinity)
                .frame(height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onTapCollapse == nil)
        .accessibilityLabel("Collapse input deck")
        .accessibilityHint("Tap or swipe down to hide keyboard and trackpad")
    }
}

// MARK: - Top Utility Bar (Theme-Matched: Studio Mono / Clear Glass / OLED Touch Bar)

private struct ControlDeckUtilityBar<LeadingContent: View>: View {
    @Binding var mode: ControlDeckSurfaceMode
    @Binding var layer: ControlMacKeyboardLayer
    @Binding var theme: ControlKeyboardTheme
    @Binding var trackpadSpeed: ControlTrackpadSpeed
    @Binding var showsMacKeys: Bool
    let style: ControlDeckLayoutStyle
    let isInputEnabled: Bool
    let isDictating: Bool
    let hasActiveModifiers: Bool
    let onShortcut: (ControlDeckShortcut) -> Void
    let onClearModifiers: () -> Void
    let onPasteClipboard: (() -> Void)?
    let onToggleDictation: (() -> Void)?
    let onDismiss: (() -> Void)?
    @ViewBuilder let leadingContent: () -> LeadingContent

    @State private var barWidth: CGFloat = 400
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// Always keep a compact hide button reachable in sheet mode, including upright iPhone `.systemKeyboard`.
    private var showsHideButton: Bool {
        true
    }

    private var shortcuts: [ControlDeckShortcut] {
        mode == .trackpad ? ControlDeckShortcut.trackpadDefaults : ControlDeckShortcut.keyboardDefaults
    }

    var body: some View {
        barRow
            .frame(height: 38)
            .padding(.horizontal, mode == .systemKeyboard ? 0 : (theme == .spaceBlack ? 6 : 3))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
            .background {
                if theme == .spaceBlack, mode != .systemKeyboard {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.black)
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(ControlDesign.chrome.opacity(0.08), lineWidth: 0.6)
                        }
                }
            }
    }

    private var barRow: some View {
        let isNarrow = barWidth < 336
        return HStack(spacing: theme == .spaceBlack ? 4.5 : (isNarrow ? 3.5 : 5)) {
            leadingContent()

            if mode == .systemKeyboard {
                if style == .duoPane { Spacer(minLength: 0) }
                gearMenuButton
                barIconButton("hand.point.up.left") { mode = .trackpad }
                    .accessibilityLabel("Trackpad")
                barIconButton("command", isOn: showsMacKeys) {
                    withAnimation(.snappy(duration: 0.2)) { showsMacKeys.toggle() }
                }
                .accessibilityLabel("Mac keys")
                .accessibilityAddTraits(showsMacKeys ? .isSelected : [])
            } else {
                keyboardBarItems(isNarrow: isNarrow)
            }

            if style == .sheet, showsHideButton, let onDismiss {
                hideDeckButton(action: onDismiss)
            }
        }
    }

    @ViewBuilder
    private func keyboardBarItems(isNarrow: Bool) -> some View {
            if mode != .trackpad {
                layerMenuButton
                // On very narrow (< 336 pt) Slide Over / Split View windows, keep shortcuts & hide readable;
                // native iOS keyboard remains 1 tap away inside the gear menu.
                if !isNarrow {
                    globeButton
                }
            }

            gearMenuButton

            shortcutsStrip

            if let onToggleDictation {
                micButton(action: onToggleDictation)
            }

            modeSwitcher
    }

    private var layerMenuButton: some View {
        ControlStableMenu.stable(token: AnyHashable([
            String(describing: layer), String(describing: mode), String(describing: theme),
        ])) {
            ForEach(ControlMacKeyboardLayer.allCases) { candidate in
                Button {
                    AppHaptics.selection()
                    layer = candidate
                    if mode == .systemKeyboard { mode = .keyboard }
                } label: {
                    if layer == candidate && (mode == .keyboard || mode == .keyboardAndTrackpad) {
                        Label(candidate.menuTitle, systemImage: "checkmark")
                    } else {
                        Text(candidate.menuTitle)
                    }
                }
            }
        } label: {
            Group {
                switch theme {
                case .vampStudio, .paper:
                    HStack(spacing: 3) {
                        Text(layer.rawValue)
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .opacity(0.58)
                    }
                    .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                    .padding(.horizontal, 9)
                    .frame(height: 30)
                    .background(ControlDesign.chromeFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme == .paper ? ControlPaper.ink : ControlDesign.chrome.opacity(0.08), lineWidth: theme == .paper ? 1 : 0.6))
                    .contentShape(Capsule())

                case .liquidGlass:
                    HStack(spacing: 3) {
                        Text(layer.rawValue)
                            .font(.system(size: 12.5, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .opacity(0.65)
                    }
                    .foregroundStyle(ControlDesign.chrome.opacity(0.95))
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(ControlDesign.chromeFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(controlLiquidGlassRim(alpha: 0.34), lineWidth: 0.7))
                    .contentShape(Capsule())

                case .spaceBlack:
                    HStack(spacing: 2.5) {
                        Text(layer.rawValue)
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .opacity(0.58)
                    }
                    .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
        .accessibilityLabel("Keyboard layer, \(layer.rawValue)")
    }

    private var globeButton: some View {
        Button {
            AppHaptics.selection()
            mode = (mode == .systemKeyboard) ? .keyboard : .systemKeyboard
        } label: {
            let isActive = (mode == .systemKeyboard)
            Image(systemName: "globe")
                .font(.system(size: theme == .spaceBlack ? 14 : 15, weight: .medium))
                .foregroundStyle(isActive ? .white : ControlDesign.chrome.opacity(theme == .liquidGlass ? 0.88 : 0.78))
                .frame(width: theme == .spaceBlack ? 28 : 30, height: theme == .spaceBlack ? 28 : 32)
                .background {
                    if isActive {
                        if theme == .spaceBlack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ControlDesign.primary)
                        } else {
                            Circle().fill(ControlDesign.primary)
                        }
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(mode == .systemKeyboard ? "Switch to Mac keys" : "Switch to iPhone keyboard")
        .accessibilityAddTraits(mode == .systemKeyboard ? [.isButton, .isSelected] : .isButton)
    }

    private var gearMenuButton: some View {
        ControlStableMenu.stable(token: AnyHashable([
            String(describing: layer), String(describing: mode), String(describing: theme),
            String(describing: trackpadSpeed), String(describing: style),
            String(onPasteClipboard != nil), String(isInputEnabled), String(hasActiveModifiers),
            String(onDismiss != nil),
        ])) {
            Section {
                Button {
                    AppHaptics.selection()
                    mode = (mode == .systemKeyboard) ? .keyboard : .systemKeyboard
                } label: {
                    Label(
                        mode == .systemKeyboard ? "Use Mac Keys" : "Use iPhone Keyboard",
                        systemImage: "globe"
                    )
                }
                if mode == .systemKeyboard, style == .sheet, let onDismiss {
                    Button {
                        AppHaptics.selection()
                        onDismiss()
                    } label: {
                        Label("Hide Keyboard", systemImage: "keyboard.chevron.compact.down")
                    }
                }
            }

            if theme != .paper { Section("Keyboard Theme") {
                ForEach(ControlKeyboardTheme.choices) { candidate in
                    Button {
                        AppHaptics.selection()
                        theme = candidate
                    } label: {
                        Label(
                            candidate.displayName,
                            systemImage: theme == candidate ? "checkmark" : candidate.menuSymbol
                        )
                    }
                }
            } }

            Section("Trackpad Speed") {
                ForEach(ControlTrackpadSpeed.allCases) { speed in
                    Button {
                        AppHaptics.selection()
                        trackpadSpeed = speed
                    } label: {
                        Label(
                            speed.displayName,
                            systemImage: trackpadSpeed == speed ? "checkmark" : "cursorarrow.motionlines"
                        )
                    }
                }
            }

            Section("Deck Layout") {
                Button {
                    AppHaptics.selection()
                    mode = .keyboardAndTrackpad
                } label: {
                    Label(
                        "Keyboard + Trackpad Together",
                        systemImage: mode == .keyboardAndTrackpad ? "checkmark" : "rectangle.split.1x2"
                    )
                }
                Button {
                    AppHaptics.selection()
                    mode = .trackpad
                } label: {
                    Label(
                        "Trackpad Only",
                        systemImage: mode == .trackpad ? "checkmark" : "hand.point.up.left"
                    )
                }
            }

            Section("Keyboard Layers") {
                ForEach(ControlMacKeyboardLayer.allCases) { candidate in
                    Button {
                        AppHaptics.selection()
                        layer = candidate
                        if mode != .keyboardAndTrackpad { mode = .keyboard }
                    } label: {
                        Label(
                            candidate.menuTitle,
                            systemImage: ((mode == .keyboard || mode == .keyboardAndTrackpad) && layer == candidate) ? "checkmark" : "keyboard"
                        )
                    }
                }
            }

            Section("Quick Actions") {
                if let onPasteClipboard {
                    Button {
                        AppHaptics.selection()
                        onPasteClipboard()
                    } label: {
                        Label("Paste Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .disabled(!isInputEnabled)
                }
                if hasActiveModifiers {
                    Button(role: .destructive) {
                        onClearModifiers()
                    } label: {
                        Label("Release Active Modifiers", systemImage: "xmark.circle")
                    }
                }
                if style == .sheet, let onDismiss {
                    Button {
                        AppHaptics.selection()
                        onDismiss()
                    } label: {
                        Label("Hide Input Deck", systemImage: "chevron.down.circle")
                    }
                }
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: theme == .spaceBlack ? 13.5 : 14.5, weight: .medium))
                .foregroundStyle(ControlDesign.chrome.opacity(theme == .liquidGlass ? 0.84 : 0.72))
                .frame(width: theme == .spaceBlack ? 26 : 28, height: theme == .spaceBlack ? 28 : 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Keyboard theme and options")
    }

    private var shortcutsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: theme == .spaceBlack ? 5 : 4) {
                ForEach(shortcuts) { shortcut in
                    Button {
                        onShortcut(shortcut)
                    } label: {
                        shortcutLabel(shortcut)
                    }
                    .buttonStyle(ControlPressStyle())
                    .disabled(!isInputEnabled)
                    .accessibilityLabel(shortcut.accessibilityName)
                }
            }
            .padding(.trailing, 18)
        }
        .mask {
            HStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 22)
            }
        }
        .frame(minWidth: 44, maxWidth: .infinity)
    }

    @ViewBuilder
    private func shortcutLabel(_ shortcut: ControlDeckShortcut) -> some View {
        switch theme {
        case .vampStudio, .paper:
            Text(shortcut.label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(ControlDesign.chrome.opacity(0.86))
                .padding(.horizontal, 6.5)
                .frame(height: 32)
                .contentShape(Rectangle())

        case .liquidGlass:
            Text(shortcut.label)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                .padding(.horizontal, 6.5)
                .frame(height: 32)
                .contentShape(Rectangle())

        case .spaceBlack:
            Text(shortcut.label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                .padding(.horizontal, 8.5)
                .frame(height: 28)
                .background(Color(white: 0.145), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func micButton(action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Image(systemName: isDictating ? "mic.fill" : "mic")
                .font(.system(size: theme == .spaceBlack ? 13.5 : 14.5, weight: isDictating ? .semibold : .medium))
                .foregroundStyle(isDictating ? .white : ControlDesign.chrome.opacity(theme == .liquidGlass ? 0.88 : 0.80))
                .frame(width: theme == .spaceBlack ? 28 : 30, height: theme == .spaceBlack ? 28 : 32)
                .background {
                    if isDictating {
                        if theme == .spaceBlack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ControlDesign.primary)
                        } else {
                            Circle().fill(ControlDesign.primary)
                        }
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .disabled(!isInputEnabled)
        .accessibilityLabel(isDictating ? "Stop voice dictation" : "Voice dictation")
        .accessibilityAddTraits(isDictating ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private var modeSwitcher: some View {
        switch theme {
        case .vampStudio, .paper:
            Button {
                AppHaptics.selection()
                switch mode {
                case .trackpad: mode = .preferredKeyboard
                case .keyboard, .systemKeyboard: mode = .keyboardAndTrackpad
                case .keyboardAndTrackpad: mode = .trackpad
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(ControlDesign.primary)
                        .frame(width: 5.5, height: 5.5)
                    Text(mode == .trackpad ? "KEYS" : (mode == .keyboardAndTrackpad ? "PAD" : "BOTH"))
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .tracking(0.8)
                        .foregroundStyle(ControlDesign.chrome.opacity(0.94))
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(ControlDesign.chromeFill, in: Capsule())
                .overlay(Capsule().strokeBorder(theme == .paper ? ControlPaper.ink : ControlDesign.chrome.opacity(0.13), lineWidth: theme == .paper ? 1 : 0.6))
                .contentShape(Capsule())
            }
            .buttonStyle(ControlPressStyle())
            .accessibilityLabel(mode == .trackpad ? "Switch to keyboard" : (mode == .keyboardAndTrackpad ? "Switch to trackpad" : "Show keyboard and trackpad together"))

        case .liquidGlass:
            // Clear-glass segmented [Keyboard | Split | Trackpad] capsule.
            HStack(spacing: 2) {
                Button {
                    AppHaptics.selection()
                    mode = .preferredKeyboard
                } label: {
                    let isKeyboard = mode == .keyboard || mode == .systemKeyboard
                    Image(systemName: "keyboard")
                        .font(.system(size: 11.5, weight: isKeyboard ? .semibold : .medium))
                        .foregroundStyle(isKeyboard ? ControlDesign.chrome : ControlDesign.chrome.opacity(0.62))
                        .frame(width: 28, height: 26)
                        .background {
                            if isKeyboard {
                                Capsule()
                                    .fill(ControlDesign.chrome.opacity(0.20))
                                    .overlay(Capsule().strokeBorder(ControlDesign.chrome.opacity(0.30), lineWidth: 0.5))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Keyboard")
                .accessibilityAddTraits((mode == .keyboard || mode == .systemKeyboard) ? [.isButton, .isSelected] : .isButton)

                Button {
                    AppHaptics.selection()
                    mode = .keyboardAndTrackpad
                } label: {
                    let isBoth = mode == .keyboardAndTrackpad
                    Image(systemName: "rectangle.split.1x2")
                        .font(.system(size: 11.0, weight: isBoth ? .semibold : .medium))
                        .foregroundStyle(isBoth ? ControlDesign.chrome : ControlDesign.chrome.opacity(0.62))
                        .frame(width: 28, height: 26)
                        .background {
                            if isBoth {
                                Capsule()
                                    .fill(ControlDesign.chrome.opacity(0.20))
                                    .overlay(Capsule().strokeBorder(ControlDesign.chrome.opacity(0.30), lineWidth: 0.5))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Keyboard and trackpad together")
                .accessibilityAddTraits(mode == .keyboardAndTrackpad ? [.isButton, .isSelected] : .isButton)

                Button {
                    AppHaptics.selection()
                    mode = .trackpad
                } label: {
                    let isTrackpad = mode == .trackpad
                    Image(systemName: "hand.point.up.left")
                        .font(.system(size: 11.5, weight: isTrackpad ? .semibold : .medium))
                        .foregroundStyle(isTrackpad ? ControlDesign.chrome : ControlDesign.chrome.opacity(0.62))
                        .frame(width: 28, height: 26)
                        .background {
                            if isTrackpad {
                                Capsule()
                                    .fill(ControlDesign.chrome.opacity(0.20))
                                    .overlay(Capsule().strokeBorder(ControlDesign.chrome.opacity(0.30), lineWidth: 0.5))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Trackpad")
                .accessibilityAddTraits(mode == .trackpad ? [.isButton, .isSelected] : .isButton)
            }
            .padding(2)
            .background(ControlDesign.chrome.opacity(0.05), in: Capsule())
            .overlay(Capsule().strokeBorder(controlLiquidGlassRim(alpha: 0.28), lineWidth: 0.65))

        case .spaceBlack:
            Button {
                AppHaptics.selection()
                switch mode {
                case .trackpad: mode = .preferredKeyboard
                case .keyboard, .systemKeyboard: mode = .keyboardAndTrackpad
                case .keyboardAndTrackpad: mode = .trackpad
                }
            } label: {
                let symbol: String = switch mode {
                case .trackpad: "keyboard"
                case .keyboard, .systemKeyboard: "rectangle.split.1x2"
                case .keyboardAndTrackpad: "rectangle.and.hand.point.up.left"
                }
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ControlDesign.chrome)
                    .frame(width: 34, height: 28)
                    .background(Color(white: 0.19), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(ControlPressStyle())
            .accessibilityLabel(mode == .trackpad ? "Switch to keyboard" : (mode == .keyboardAndTrackpad ? "Switch to trackpad" : "Show keyboard and trackpad together"))
        }
    }

    private func hideDeckButton(action: @escaping () -> Void) -> some View {
        barIconButton("chevron.down", action: action)
        .accessibilityIdentifier("control.deck.hide")
        .accessibilityLabel(mode == .trackpad ? "Hide trackpad" : "Hide keyboard")
    }

    private func barIconButton(_ iconName: String, isOn: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            Group {
                switch theme {
                case .vampStudio, .paper:
                    Image(systemName: iconName)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(isOn ? ControlDesign.chromeInverse : ControlDesign.chrome.opacity(0.86))
                        .frame(width: 30, height: 30)
                        .background(isOn ? ControlDesign.chrome : ControlDesign.chromeFill, in: Circle())
                        .overlay(Circle().strokeBorder(theme == .paper ? ControlPaper.ink : ControlDesign.chrome.opacity(0.13), lineWidth: theme == .paper ? 1 : 0.6))
                        .contentShape(Circle())

                case .liquidGlass:
                    Image(systemName: iconName)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(isOn ? ControlDesign.chromeInverse : ControlDesign.chrome.opacity(0.92))
                        .frame(width: 30, height: 30)
                        .background(isOn ? ControlDesign.chrome : ControlDesign.chromeFill, in: Circle())
                        .overlay(Circle().strokeBorder(controlLiquidGlassRim(alpha: 0.28), lineWidth: 0.65))
                        .contentShape(Circle())

                case .spaceBlack:
                    Image(systemName: iconName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isOn ? ControlDesign.chromeInverse : ControlDesign.chrome.opacity(0.88))
                        .frame(width: 30, height: 28)
                        .background(Color(white: isOn ? 1 : 0.15), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
            .frame(width: mode == .systemKeyboard ? 34 : nil, height: mode == .systemKeyboard ? 38 : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
    }
}

// MARK: - 5-Row Mac Hardware Keyboard Grid

private struct ControlMacKeyboardGrid: View {
    let layer: ControlMacKeyboardLayer
    let theme: ControlKeyboardTheme
    let modifierState: ControlModifierLatchState
    let onKeySpec: (ControlMacKeySpec) -> Void

    private var rowSpacing: CGFloat {
        switch theme {
        case .vampStudio, .liquidGlass, .paper: 5.5
        case .spaceBlack: 4.5
        }
    }

    private var keySpacing: CGFloat { 4.5 }

    var body: some View {
        let rows = ControlMacKeyboardLayout.rows(for: layer)
        let isShifted = modifierState.isActive(.shift)
        let isUpperLetters = isShifted != modifierState.capsLock

        VStack(spacing: rowSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                ControlMacKeyboardRow(
                    keys: row,
                    isBottomRow: rowIndex == rows.count - 1,
                    theme: theme,
                    keySpacing: keySpacing,
                    modifierState: modifierState,
                    isShifted: isShifted,
                    isUpperLetters: isUpperLetters,
                    onKeySpec: onKeySpec
                )
                .frame(maxHeight: .infinity)
            }
        }
    }
}

private struct ControlMacKeyboardRow: View {
    let keys: [ControlMacKeySpec]
    let isBottomRow: Bool
    let theme: ControlKeyboardTheme
    let keySpacing: CGFloat
    let modifierState: ControlModifierLatchState
    let isShifted: Bool
    let isUpperLetters: Bool
    let onKeySpec: (ControlMacKeySpec) -> Void

    var body: some View {
        GeometryReader { proxy in
            let effectiveSpacing: CGFloat = proxy.size.width < 340 ? min(keySpacing, 2.5) : keySpacing
            let totalWeight = keys.reduce(CGFloat(0)) { $0 + $1.weight }
            let totalSpacing = effectiveSpacing * CGFloat(max(keys.count - 1, 0))
            let usableWidth = max(proxy.size.width - totalSpacing, 0)

            HStack(spacing: effectiveSpacing) {
                ForEach(Array(keys.enumerated()), id: \.element.id) { index, key in
                    let width = totalWeight > 0 ? (usableWidth * (key.weight / totalWeight)) : 0
                    let isBottomOuterCorner = isBottomRow && (index == 0 || index == keys.count - 1)
                    ControlMacKeycapView(
                        spec: key,
                        theme: theme,
                        isBottomOuterCorner: isBottomOuterCorner,
                        isLatched: isKeyLatched(key),
                        isLocked: isKeyLocked(key),
                        isShifted: isShifted,
                        isUpperLetters: isUpperLetters,
                        onTrigger: { onKeySpec(key) }
                    )
                    .frame(width: max(width, 1), height: proxy.size.height)
                }
            }
        }
    }

    private func isKeyLatched(_ spec: ControlMacKeySpec) -> Bool {
        switch spec.kind {
        case .capsLock:
            return modifierState.capsLock
        case .modifier(let flag, _, _, _, _):
            return modifierState.isActive(flag)
        default:
            return false
        }
    }

    private func isKeyLocked(_ spec: ControlMacKeySpec) -> Bool {
        switch spec.kind {
        case .capsLock:
            return modifierState.capsLock
        case .modifier(let flag, _, _, _, _):
            return modifierState.isLocked(flag)
        default:
            return false
        }
    }
}

/// Tactile Mac hardware keycap with theme-matched surface & legends, instant frame-0
/// crimson press feedback, hysteresis cancel-on-drag-out, and hold-to-repeat for Delete/Arrows/Space.
private struct ControlMacKeycapView: View {
    let spec: ControlMacKeySpec
    let theme: ControlKeyboardTheme
    let isBottomOuterCorner: Bool
    let isLatched: Bool
    let isLocked: Bool
    let isShifted: Bool
    let isUpperLetters: Bool
    let onTrigger: () -> Void

    @State private var isPressed = false
    @State private var isInsideBounds = true
    @State private var didRepeat = false
    @State private var repeatTask: Task<Void, Never>?

    private var repeatsOnHold: Bool {
        if case .special(_, _, _, _, let repeats) = spec.kind { return repeats }
        return false
    }

    private var accessibilityTitle: String {
        switch spec.kind {
        case .character(_, let primary, let secondary, let isLetter):
            if isLetter { return isUpperLetters ? primary.uppercased() : primary }
            if let secondary, isShifted { return secondary }
            return primary
        case .directSymbol(_, let label, _):
            return label
        case .special(_, _, _, let name, _):
            return name
        case .modifier(_, _, _, _, let name):
            return name
        case .capsLock:
            return "Caps Lock"
        }
    }

    private var keyCornerRadius: CGFloat {
        switch theme {
        case .vampStudio, .paper:
            return 7.5
        case .liquidGlass:
            return isBottomOuterCorner ? 13 : 9
        case .spaceBlack:
            return 6
        }
    }

    /// True when the key should render in its active Vamp crimson highlight.
    private var isCrimsonActive: Bool {
        if isPressed { return true }
        // In Space Black, Caps Lock shows its physical glowing green MacBook LED instead of turning crimson.
        if theme == .spaceBlack && spec.isCapsLockKey { return false }
        return isLatched
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let shape = RoundedRectangle(cornerRadius: keyCornerRadius, style: .continuous)

            ZStack {
                keycapBackground(shape: shape)

                // Physical MacBook Pro Caps Lock LED indicator in Space Black theme
                if theme == .spaceBlack && spec.isCapsLockKey {
                    VStack {
                        HStack {
                            Circle()
                                .fill(isLatched ? Color(red: 0.24, green: 0.90, blue: 0.44) : ControlDesign.chrome.opacity(0.24))
                                .frame(width: 3.5, height: 3.5)
                                .shadow(
                                    color: isLatched ? Color(red: 0.24, green: 0.90, blue: 0.44).opacity(0.75) : .clear,
                                    radius: 3
                                )
                                .padding(.top, 5)
                                .padding(.leading, 5)
                            Spacer(minLength: 0)
                        }
                        Spacer(minLength: 0)
                    }
                    .allowsHitTesting(false)
                }

                keyLabel(size: size)
                    // White on a crimson key, ink on a paper one.
                    .environment(\.colorScheme, theme == .paper && !isCrimsonActive ? .light : .dark)

                if isLocked && !(theme == .spaceBlack && spec.isCapsLockKey) {
                    VStack {
                        HStack {
                            Spacer(minLength: 0)
                            Circle()
                                .fill(ControlDesign.chrome)
                                .frame(width: 4.5, height: 4.5)
                                .padding(.top, 4)
                                .padding(.trailing, 4)
                        }
                        Spacer(minLength: 0)
                    }
                    .allowsHitTesting(false)
                }
            }
            .scaleEffect(isPressed ? 0.955 : 1.0)
            .contentShape(shape)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let hitRect = CGRect(origin: .zero, size: size).insetBy(dx: -14, dy: -14)
                        let inside = hitRect.contains(value.location)
                        if !isPressed && inside && repeatTask == nil && !didRepeat {
                            isPressed = true
                            isInsideBounds = true
                            didRepeat = false
                            AppHaptics.impact(.light)
                            if repeatsOnHold {
                                startRepeatLoop()
                            }
                        } else if isInsideBounds != inside {
                            isInsideBounds = inside
                            isPressed = inside
                            if !inside {
                                repeatTask?.cancel()
                                repeatTask = nil
                            }
                        }
                    }
                    .onEnded { _ in
                        repeatTask?.cancel()
                        repeatTask = nil
                        let shouldFire = isInsideBounds && !didRepeat
                        didRepeat = false
                        isInsideBounds = true
                        withAnimation(.easeOut(duration: 0.11)) {
                            isPressed = false
                        }
                        if shouldFire {
                            onTrigger()
                        }
                    }
            )
            .onDisappear {
                repeatTask?.cancel()
                repeatTask = nil
                isPressed = false
                didRepeat = false
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(isLatched ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            AppHaptics.impact(.light)
            onTrigger()
        }
    }

    @ViewBuilder
    private func keycapBackground(shape: RoundedRectangle) -> some View {
        switch theme {
        case .paper:
            shape
                .fill(isCrimsonActive ? ControlDesign.primary : spec.isControlTone ? Color(hex: 0xEFEFEC) : .white)
                .overlay { shape.strokeBorder(isCrimsonActive ? ControlDesign.primary : ControlPaper.ink, lineWidth: 1) }

        case .vampStudio:
            shape
                .fill(studioFill)
                .overlay {
                    shape.strokeBorder(studioRim, lineWidth: 0.6)
                }
                .shadow(color: Color.black.opacity(0.65), radius: 0.5, y: 1.5)

        case .liquidGlass:
            if isCrimsonActive {
                shape
                    .fill(ControlDesign.primary.opacity(0.92))
                    .overlay {
                        shape.strokeBorder(controlLiquidGlassRim(alpha: 0.52), lineWidth: 0.75)
                    }
                    .shadow(color: ControlDesign.primary.opacity(0.45), radius: 8, y: 2)
            } else {
                shape
                    .fill(
                        LinearGradient(
                            colors: [
                                ControlDesign.chrome.opacity(spec.isControlTone ? 0.065 : 0.125),
                                ControlDesign.chrome.opacity(spec.isControlTone ? 0.030 : 0.065)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay {
                        shape.strokeBorder(
                            controlLiquidGlassRim(alpha: spec.isControlTone ? 0.18 : 0.28),
                            lineWidth: 0.65
                        )
                    }
            }

        case .spaceBlack:
            shape
                .fill(spaceBlackFill)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                ControlDesign.chrome.opacity(isCrimsonActive ? 0.35 : 0.11),
                                ControlDesign.chrome.opacity(0.02)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.55
                    )
                }
        }
    }

    private var studioFill: LinearGradient {
        if isCrimsonActive {
            return LinearGradient(
                colors: [ControlDesign.primary, Color(red: 0.68, green: 0.13, blue: 0.27)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        if spec.isReturnKey {
            return LinearGradient(
                colors: [Color(white: 0.95), Color(white: 0.86)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        if spec.isEscKey {
            return LinearGradient(
                colors: [Color(red: 0.22, green: 0.10, blue: 0.14), Color(red: 0.17, green: 0.08, blue: 0.11)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        if spec.isControlTone {
            return LinearGradient(
                colors: [Color(red: 0.145, green: 0.150, blue: 0.168), Color(red: 0.118, green: 0.122, blue: 0.138)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [Color(red: 0.205, green: 0.212, blue: 0.236), Color(red: 0.165, green: 0.172, blue: 0.192)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var studioRim: Color {
        if isCrimsonActive { return ControlDesign.chrome.opacity(0.30) }
        if spec.isEscKey { return ControlDesign.primary.opacity(0.42) }
        if spec.isReturnKey { return ControlDesign.chrome.opacity(0.50) }
        return ControlDesign.chrome.opacity(0.08)
    }

    private var spaceBlackFill: Color {
        if isCrimsonActive { return ControlDesign.primary }
        if spec.isCapsLockKey && isLatched { return Color(red: 0.155, green: 0.162, blue: 0.176) }
        return Color(red: 0.115, green: 0.118, blue: 0.128)
    }

    @ViewBuilder
    private func keyLabel(size: CGSize) -> some View {
        let compact = size.height < 38
        switch theme {
        case .vampStudio, .paper:
            studioKeyLabel(compact: compact)
        case .liquidGlass:
            liquidGlassKeyLabel(compact: compact)
        case .spaceBlack:
            spaceBlackKeyLabel(compact: compact)
        }
    }

    @ViewBuilder
    private func studioKeyLabel(compact: Bool) -> some View {
        switch spec.kind {
        case .character(_, let primary, let secondary, let isLetter):
            if let secondary {
                VStack(spacing: compact ? 0 : 0.5) {
                    Text(primary)
                        .font(.system(size: compact ? 12 : 13.5, weight: isShifted ? .medium : .semibold, design: .monospaced))
                        .foregroundStyle(isShifted ? ControlDesign.chrome.opacity(theme == .paper ? 0.62 : 0.42) : ControlDesign.chrome.opacity(0.95))
                    Text(secondary)
                        .font(.system(size: compact ? 8.5 : 9.5, weight: isShifted ? .bold : .medium, design: .monospaced))
                        .foregroundStyle(isShifted ? ControlDesign.chrome : ControlDesign.chrome.opacity(theme == .paper ? 0.62 : 0.42))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            } else {
                Text(isLetter && isUpperLetters ? primary.uppercased() : primary)
                    .font(.system(size: compact ? 14.5 : 16.5, weight: .medium))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.96))
                    .lineLimit(1)
            }

        case .directSymbol(_, let label, _):
            Text(label)
                .font(.system(size: compact ? 14 : 15.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(ControlDesign.chrome.opacity(0.95))
                .lineLimit(1)

        case .special(_, let label, let symbol, _, _):
            if spec.isSpaceKey {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(isPressed ? ControlDesign.chrome.opacity(0.92) : ControlDesign.chrome.opacity(0.24))
                    .frame(width: 34, height: 2.5)
            } else if spec.isEscKey {
                Text("esc")
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(isPressed ? ControlDesign.chrome : ControlDesign.endInk)
            } else if spec.isReturnKey {
                Text("return")
                    .font(.system(size: compact ? 11 : 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(isPressed ? ControlDesign.chrome : Color(white: 0.08))
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 12.5 : 14, weight: .medium))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.88))
            } else if let label {
                Text(label)
                    .font(.system(size: compact ? 10.5 : 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }

        case .modifier(_, let label, let symbol, let activeSymbol, _):
            if let symbol {
                Image(systemName: (isLatched || isPressed) ? (activeSymbol ?? symbol) : symbol)
                    .font(.system(size: compact ? 12.5 : 14, weight: .medium))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.86))
            } else if let label {
                Text(label)
                    .font(.system(size: compact ? 13.5 : 15, weight: .semibold))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.86))
            }

        case .capsLock:
            Image(systemName: isLatched ? "capslock.fill" : "capslock")
                .font(.system(size: compact ? 12.5 : 14, weight: .medium))
                .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.86))
        }
    }

    @ViewBuilder
    private func liquidGlassKeyLabel(compact: Bool) -> some View {
        switch spec.kind {
        case .character(_, let primary, let secondary, let isLetter):
            if let secondary {
                VStack(spacing: 0) {
                    Text(primary)
                        .font(.system(size: compact ? 13 : 14.5, weight: isShifted ? .regular : .medium))
                        .foregroundStyle(isShifted ? ControlDesign.chrome.opacity(0.45) : ControlDesign.chrome.opacity(0.96))
                    Text(secondary)
                        .font(.system(size: compact ? 8.5 : 9.5, weight: isShifted ? .semibold : .regular))
                        .foregroundStyle(isShifted ? ControlDesign.chrome : ControlDesign.chrome.opacity(0.48))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            } else {
                Text(isLetter && isUpperLetters ? primary.uppercased() : primary)
                    .font(.system(size: compact ? 15.5 : 17.5, weight: .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.96))
                    .lineLimit(1)
            }

        case .directSymbol(_, let label, _):
            Text(label)
                .font(.system(size: compact ? 15 : 17, weight: .medium))
                .foregroundStyle(ControlDesign.chrome.opacity(0.96))
                .lineLimit(1)

        case .special(_, let label, let symbol, _, _):
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 13 : 14.5, weight: .medium))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.90))
            } else if let label {
                Text(label)
                    .font(.system(size: compact ? 11.5 : (spec.isSpaceKey ? 13 : 12.5), weight: .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity(spec.isControlTone ? 0.88 : 0.94))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

        case .modifier(_, let label, let symbol, let activeSymbol, _):
            if let symbol {
                Image(systemName: (isLatched || isPressed) ? (activeSymbol ?? symbol) : symbol)
                    .font(.system(size: compact ? 13 : 14.5, weight: .medium))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.90))
            } else if let label {
                Text(label)
                    .font(.system(size: compact ? 14 : 16, weight: (isLatched || isPressed) ? .semibold : .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.90))
            }

        case .capsLock:
            Image(systemName: isLatched ? "capslock.fill" : "capslock")
                .font(.system(size: compact ? 13 : 14.5, weight: .medium))
                .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.90))
        }
    }

    @ViewBuilder
    private func spaceBlackKeyLabel(compact: Bool) -> some View {
        switch spec.kind {
        case .character(_, let primary, let secondary, let isLetter):
            if let secondary {
                // Authentic MacBook layout: shifted symbol on top, base key on bottom.
                VStack(spacing: compact ? 0 : 1) {
                    Text(secondary)
                        .font(.system(size: compact ? 8.5 : 9.5, weight: isShifted ? .semibold : .regular))
                        .foregroundStyle(isShifted ? ControlDesign.chrome : ControlDesign.chrome.opacity(0.50))
                    Text(primary)
                        .font(.system(size: compact ? 12 : 13.5, weight: .regular))
                        .foregroundStyle(isShifted ? ControlDesign.chrome.opacity(0.45) : ControlDesign.chrome.opacity(0.95))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            } else {
                // Laser-etched uppercase MacBook hardware keycaps (brighter/crisper when Shift or Caps is active).
                Text(isLetter ? primary.uppercased() : primary)
                    .font(.system(size: compact ? 13 : 14.5, weight: (isLetter && isUpperLetters) ? .medium : .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLetter && isUpperLetters) ? 1.0 : 0.92))
                    .lineLimit(1)
            }

        case .directSymbol(_, let label, _):
            Text(label)
                .font(.system(size: compact ? 13.5 : 15, weight: .regular))
                .foregroundStyle(ControlDesign.chrome.opacity(0.94))
                .lineLimit(1)

        case .special(_, let label, let symbol, _, _):
            if spec.isSpaceKey {
                EmptyView()
            } else if spec.isEscKey || spec.isReturnKey {
                Text(label ?? "")
                    .font(.system(size: compact ? 10 : 11, weight: .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.86))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: spec.isEscKey ? .bottomLeading : .bottomTrailing)
                    .padding(.horizontal, 6)
                    .padding(.bottom, compact ? 4 : 5)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 12 : 13.5, weight: .light))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.86))
            } else if let label {
                Text(label)
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.88))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }

        case .modifier(_, let label, let symbol, let activeSymbol, _):
            if let symbol {
                Image(systemName: (isLatched || isPressed) ? (activeSymbol ?? symbol) : symbol)
                    .font(.system(size: compact ? 12 : 13.5, weight: .light))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.86))
            } else if let label {
                Text(label)
                    .font(.system(size: compact ? 13 : 14.5, weight: .regular))
                    .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.86))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: spec.isBottomRowModifierGlyph ? .topTrailing : .center)
                    .padding(.top, spec.isBottomRowModifierGlyph ? (compact ? 3.5 : 5) : 0)
                    .padding(.trailing, spec.isBottomRowModifierGlyph ? 5.5 : 0)
            }

        case .capsLock:
            Image(systemName: isLatched ? "capslock.fill" : "capslock")
                .font(.system(size: compact ? 12 : 13.5, weight: .light))
                .foregroundStyle(ControlDesign.chrome.opacity((isLatched || isPressed) ? 1.0 : 0.86))
        }
    }

    private func startRepeatLoop() {
        repeatTask?.cancel()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(360))
            guard !Task.isCancelled else { return }
            didRepeat = true
            while !Task.isCancelled {
                onTrigger()
                try? await Task.sleep(for: .milliseconds(65))
            }
        }
    }
}

// MARK: - Trackpad Well (Inside the Unified Deck & iPhone Duo Lower Half)

private struct ControlDeckTrackpadWell: View {
    let theme: ControlKeyboardTheme
    let sensitivity: Double
    let appliesFullAcceleration: Bool
    let isCompact: Bool
    let fillsHeight: Bool
    let fixedHeight: CGFloat?
    let onMoveDelta: (Double, Double) -> Void
    let onLeftClick: () -> Void
    let onDoubleClick: () -> Void
    let onRightClick: () -> Void
    let onMiddleClick: () -> Void
    let onScroll: (Double, Double) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void
    let onThreeFingerSwipe: (UISwipeGestureRecognizer.Direction) -> Void

    @State private var touchPoint: CGPoint?
    @State private var isDragging = false
    @State private var measuredSize: CGSize = .zero

    private var borderRadius: CGFloat {
        theme == .spaceBlack ? 11 : 17
    }

    var body: some View {
        let demoTouch: CGPoint? = {
            #if SCREENSHOTS
            if touchPoint == nil && UserDefaults.standard.bool(forKey: "VampScreenshotTrackpadTouch") && measuredSize != .zero {
                return CGPoint(x: measuredSize.width * 0.56, y: measuredSize.height * 0.48)
            }
            #endif
            return touchPoint
        }()
        ZStack {
            trackpadSurfaceFill

            // Active drag rim highlight
            RoundedRectangle(cornerRadius: borderRadius, style: .continuous)
                .strokeBorder(
                    isDragging
                        ? ControlDesign.primary.opacity(0.80)
                        : (theme == .paper ? ControlPaper.ink : theme == .spaceBlack ? ControlDesign.chrome.opacity(0.09) : Color.clear),
                    lineWidth: isDragging ? 1.5 : (theme == .paper ? 1 : 0.6)
                )

            // Subtle tactile contact indicator under the user's thumb
            if let activeTouch = demoTouch, theme == .paper {
                // Paper marks the finger with crosshairs, like a point on a drawing.
                ZStack {
                    Path { path in
                        path.move(to: CGPoint(x: activeTouch.x, y: 0))
                        path.addLine(to: CGPoint(x: activeTouch.x, y: measuredSize.height))
                        path.move(to: CGPoint(x: 0, y: activeTouch.y))
                        path.addLine(to: CGPoint(x: measuredSize.width, y: activeTouch.y))
                    }
                    .stroke(ControlDesign.primary, lineWidth: 1)
                    Circle().fill(ControlDesign.primary.opacity(isDragging ? 0.24 : 0.1))
                        .overlay { Circle().strokeBorder(ControlDesign.primary, lineWidth: 1.5) }
                        .frame(width: 46, height: 46)
                        .position(activeTouch)
                }
                .allowsHitTesting(false)
            } else if let activeTouch = demoTouch {
                ZStack {
                    Circle()
                        .fill(ControlDesign.primary.opacity(isDragging ? 0.34 : 0.24))
                        .frame(width: isDragging ? 58 : 50, height: isDragging ? 58 : 50)
                        .blur(radius: 6)
                    Circle()
                        .strokeBorder(ControlDesign.chrome.opacity(isDragging ? 0.55 : 0.30), lineWidth: 1)
                        .frame(width: isDragging ? 38 : 30, height: isDragging ? 38 : 30)
                }
                    .position(activeTouch)
                    .allowsHitTesting(false)
                }

                VStack {
                    Spacer(minLength: 0)
                    if isDragging {
                        Text("DRAGGING")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .tracking(1.1)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(ControlDesign.primary.opacity(0.9), in: Capsule())
                            .padding(.bottom, 10)
                    } else if !isCompact && demoTouch == nil {
                        Text("1-finger move · 2-finger scroll · 3-finger Mission Control & Spaces")
                            .font(.system(
                                size: 11.5,
                                weight: .medium,
                                design: theme == .vampStudio ? .monospaced : .default
                            ))
                            .foregroundStyle(ControlDesign.chrome.opacity(0.52))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                    }
                }
                .allowsHitTesting(false)

                ControlDeckTrackpadGestureView(
                    sensitivity: sensitivity,
                    appliesFullAcceleration: appliesFullAcceleration,
                    onMoveDelta: onMoveDelta,
                    onLeftClick: {
                        AppHaptics.impact(.light)
                        onLeftClick()
                    },
                    onDoubleClick: {
                        AppHaptics.impact(.light)
                        onDoubleClick()
                    },
                    onRightClick: {
                        AppHaptics.selection()
                        onRightClick()
                    },
                    onMiddleClick: {
                        AppHaptics.selection()
                        onMiddleClick()
                    },
                    onScroll: onScroll,
                    onDragStart: {
                        AppHaptics.impact(.medium)
                        isDragging = true
                        onDragStart()
                    },
                    onDragEnd: {
                        isDragging = false
                        onDragEnd()
                    },
                    onTouchLocation: { point in
                        touchPoint = point
                    },
                    onThreeFingerSwipe: onThreeFingerSwipe
                )
            }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { measuredSize = $0 }
        .frame(height: fillsHeight ? nil : fixedHeight)
        .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Trackpad")
        .accessibilityHint("Slide one finger to move pointer, tap or double-tap-and-drag, two fingers to scroll or right-click")
        .accessibilityAddTraits(.allowsDirectInteraction)
        .accessibilityAction(named: "Left click") {
            AppHaptics.impact(.light)
            onLeftClick()
        }
        .accessibilityAction(named: "Double click") {
            AppHaptics.impact(.light)
            onDoubleClick()
        }
        .accessibilityAction(named: "Right click") {
            AppHaptics.selection()
            onRightClick()
        }
        .accessibilityAction(named: "Scroll up") {
            onScroll(0, 60)
        }
        .accessibilityAction(named: "Scroll down") {
            onScroll(0, -60)
        }
    }

    @ViewBuilder
    private var trackpadSurfaceFill: some View {
        switch theme {
        case .paper:
            Color.white
        case .vampStudio:
            LinearGradient(
                colors: [
                    Color(red: 0.125, green: 0.130, blue: 0.148).opacity(0.65),
                    Color(red: 0.095, green: 0.098, blue: 0.112).opacity(0.65)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        case .liquidGlass:
            LinearGradient(
                colors: [
                    ControlDesign.chrome.opacity(0.06),
                    ControlDesign.chrome.opacity(0.02)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        case .spaceBlack:
            LinearGradient(
                colors: [
                    Color(red: 0.072, green: 0.075, blue: 0.084),
                    Color(red: 0.056, green: 0.058, blue: 0.065)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

private struct ControlDeckTrackpadGestureView: UIViewRepresentable {
    var sensitivity: Double
    var appliesFullAcceleration: Bool
    var onMoveDelta: (Double, Double) -> Void
    var onLeftClick: () -> Void
    var onDoubleClick: () -> Void
    var onRightClick: () -> Void
    var onMiddleClick: () -> Void
    var onScroll: (Double, Double) -> Void
    var onDragStart: () -> Void
    var onDragEnd: () -> Void
    var onTouchLocation: (CGPoint?) -> Void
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
        coordinator.detach(from: uiView)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: ControlDeckTrackpadGestureView
        private var lastPan: CGPoint = .zero
        private var lastLongPressTime: TimeInterval = 0
        private var lastScroll: CGPoint = .zero
        private var lastHover: CGPoint?
        private var isDragging = false
        private var didFireThreeFingerSwipe = false
        private weak var singlePanGR: UIPanGestureRecognizer?
        private weak var scrollPanGR: UIPanGestureRecognizer?
        private weak var threeFingerPanGR: UIPanGestureRecognizer?

        init(_ parent: ControlDeckTrackpadGestureView) {
            self.parent = parent
        }

        func install(on view: UIView) {
            // Fire single-tap immediately (0ms latency); two quick taps register naturally as a Mac double-click.
            let twoTap = UITapGestureRecognizer(target: self, action: #selector(handleRightTap))
            twoTap.numberOfTouchesRequired = 2

            let threeTap = UITapGestureRecognizer(target: self, action: #selector(handleMiddleTap))
            threeTap.numberOfTouchesRequired = 3

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.numberOfTapsRequired = 1
            tap.numberOfTouchesRequired = 1
            tap.require(toFail: twoTap)
            twoTap.require(toFail: threeTap)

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
            threeTap.require(toFail: threeFingerPan)

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.38

            // 1-finger double-tap-and-drag (standard macOS / iOS trackpad drag gesture).
            let doubleTapDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            doubleTapDrag.numberOfTapsRequired = 1
            doubleTapDrag.minimumPressDuration = 0.08
            doubleTapDrag.allowableMovement = 14
            // The single-tap recognizer must yield to the drag gesture; without this the
            // tap fired first and the double-tap-drag never recognized.
            tap.require(toFail: doubleTapDrag)

            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            hover.allowedTouchTypes = [
                NSNumber(value: UITouch.TouchType.direct.rawValue),
                NSNumber(value: UITouch.TouchType.pencil.rawValue)
            ]

            for gr in [tap, twoTap, threeTap, pan, scroll, threeFingerPan, longPress, doubleTapDrag, hover] {
                gr.delegate = self
                view.addGestureRecognizer(gr)
            }
        }

        func detach(from view: UIView) {
            if isDragging {
                isDragging = false
                parent.onDragEnd()
            }
            for gr in view.gestureRecognizers ?? [] {
                gr.delegate = nil
                view.removeGestureRecognizer(gr)
            }
        }

        @objc private func handleTap() { parent.onLeftClick() }
        @objc private func handleDoubleTap() { parent.onDoubleClick() }
        @objc private func handleRightTap() { parent.onRightClick() }
        @objc private func handleMiddleTap() { parent.onMiddleClick() }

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
                parent.onTouchLocation(nil)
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
                parent.onTouchLocation(gr.location(in: view))
            case .changed:
                let t = gr.translation(in: view)
                let rawDx = Double(t.x - lastPan.x)
                let rawDy = Double(t.y - lastPan.y)
                lastPan = t
                parent.onTouchLocation(gr.location(in: view))
                guard rawDx != 0 || rawDy != 0 else { return }
                let vel = gr.velocity(in: view)
                let speed = hypot(Double(vel.x), Double(vel.y))
                let gain = ControlTrackpadDynamics.gain(
                    velocityPointsPerSecond: speed,
                    userSensitivity: parent.sensitivity,
                    appliesFullAcceleration: parent.appliesFullAcceleration
                )
                parent.onMoveDelta(rawDx * gain, rawDy * gain)
            default:
                lastPan = .zero
                parent.onTouchLocation(nil)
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
                if let p = singlePanGR, p.state == .began || p.state == .changed {
                    p.isEnabled = false; p.isEnabled = true
                }
                isDragging = true
                lastPan = gr.location(in: view)
                lastLongPressTime = ProcessInfo.processInfo.systemUptime
                parent.onTouchLocation(lastPan)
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
                parent.onTouchLocation(loc)
                guard rawDx != 0 || rawDy != 0 else { return }
                let speed = hypot(rawDx, rawDy) / dt
                let gain = ControlTrackpadDynamics.gain(
                    velocityPointsPerSecond: speed,
                    userSensitivity: parent.sensitivity,
                    appliesFullAcceleration: parent.appliesFullAcceleration
                )
                parent.onMoveDelta(rawDx * gain, rawDy * gain)
            case .ended, .cancelled, .failed:
                if isDragging {
                    isDragging = false
                    parent.onDragEnd()
                }
                parent.onTouchLocation(nil)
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

// MARK: - Composer (iPhone Keyboard)

private struct ControlComposerField: View {
    static let height: CGFloat = 38
    private var fill: Color { theme == .paper ? .white : Color(white: 0.17) }

    @Binding var draft: String
    let macName: String
    let theme: ControlKeyboardTheme
    let maxLines: Int
    let isModifierLatched: Bool
    @Binding var isCodeMode: Bool
    let feedback: String?
    let onLatchedInput: (String) -> Bool
    let onSend: (String?) -> Void

    @State private var activeTextView: ControlComposerUITextView?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 6) {
                HStack(alignment: .bottom, spacing: 0) {
                    ControlComposerTextView(
                        text: $draft,
                        isPaper: theme == .paper,
                        isCodeMode: isCodeMode,
                        maxLines: maxLines,
                        onLatchedInput: onLatchedInput,
                        onTextViewReady: { activeTextView = $0 },
                        onHardwareChord: { keyCode, modifiers in
                            // Forward iPad hardware-keyboard chords (Cmd+Tab, Cmd+Space, Esc, Ctrl+Arrows).
                            // Do NOT route "" through onLatchedInput here: "" means Backspace, which
                            // fired modifier+Delete whenever a soft modifier happened to be latched.
                            NotificationCenter.default.post(
                                name: .controlComposerHardwareChord,
                                object: nil,
                                userInfo: ["keyCode": keyCode, "modifiers": modifiers.rawValue]
                            )
                        }
                    )
                        .overlay(alignment: .topLeading) {
                            if draft.isEmpty {
                                Text(isModifierLatched ? "Now press a key" : (isCodeMode ? "Code / shell for \(macName)" : "Write to \(macName)"))
                                    .font(isCodeMode ? .system(.body, design: .monospaced) : .body)
                                    .foregroundStyle(theme == .paper ? ControlPaper.ink.opacity(0.45) : ControlDesign.chrome.opacity(0.5))
                                    .lineLimit(1)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 8)
                        .padding(.leading, 13)
                        .padding(.trailing, 4)
                        .frame(minHeight: Self.height)
                    codeModeToggle
                    if draft.isEmpty { pasteButton }
                }
                .background(fill, in: shape)
                .overlay {
                    Group {
                        if theme == .paper { shape.strokeBorder(ControlPaper.ink, lineWidth: 1) }
                        else { shape.stroke(controlLiquidGlassRim(alpha: 0.28), lineWidth: 0.65) }
                    }
                    .allowsHitTesting(false)
                }

                sendButton
            }
            if let feedback, !feedback.isEmpty {
                Text(feedback)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(ControlDesign.caution)
                    .padding(.horizontal, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var codeModeToggle: some View {
        Button {
            AppHaptics.selection()
            isCodeMode.toggle()
        } label: {
            Text(isCodeMode ? "CODE" : "TXT")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(isCodeMode ? .white : (theme == .paper ? ControlPaper.ink.opacity(0.65) : ControlDesign.chrome.opacity(0.65)))
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(
                    isCodeMode ? ControlDesign.primary : (theme == .paper ? ControlPaper.ink.opacity(0.08) : ControlDesign.chrome.opacity(0.10)),
                    in: Capsule()
                )
                .frame(minWidth: 36, minHeight: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isCodeMode ? "Code mode on" : "Plain text mode on")
        .accessibilityHint("Toggles autocorrect and auto-capitalization for this Mac")
    }

    private var sendButton: some View {
        Button {
            // Read text directly from the UITextView after committing any pending autocorrect
            // so the binding cannot lag behind the final word.
            activeTextView?.acceptPendingAutocorrection()
            let latest = activeTextView?.text ?? draft
            onSend(latest)
        } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: Self.height, height: Self.height)
                .background(ControlDesign.primary, in: shape)
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .disabled(draft.isEmpty && (activeTextView?.text.isEmpty ?? true))
        .opacity((draft.isEmpty && (activeTextView?.text.isEmpty ?? true)) ? 0.45 : 1)
        .keyboardShortcut(.return, modifiers: .command)
        .accessibilityLabel("Send to \(macName)")
        .accessibilityIdentifier("control.composer.send")
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: theme == .spaceBlack ? 10 : Self.height / 2, style: .continuous)
    }

    /// The system's paste button: iOS doesn't stop to ask permission, and it dims by itself when
    /// there is no text to paste. Pastes at the caret; with the field not focused, at the end.
    private var pasteButton: some View {
        PasteButton(payloadType: String.self) { strings in
            let text = strings.joined(separator: "\n")
            let insert = #selector(UITextView.insertComposerText(_:))
            if !UIApplication.shared.sendAction(insert, to: nil, from: text, for: nil) { draft += text }
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        // The system draws its icon in white.
        .tint(theme == .paper ? Color(hex: 0x5B5C60) : fill)
        .frame(width: 42, height: Self.height)
    }
}

extension Notification.Name {
    static let controlComposerHardwareChord = Notification.Name("control.composer.hardwareChord")
}

private final class ControlComposerUITextView: UITextView {
    var onHardwareChord: ((UInt16, KeyboardModifierFlags) -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        let commands: [UIKeyCommand] = [
            UIKeyCommand(input: "\t", modifierFlags: .command, action: #selector(forwardCmdTab)),
            UIKeyCommand(input: " ", modifierFlags: .command, action: #selector(forwardCmdSpace)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(forwardEscape)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: .control, action: #selector(forwardCtrlLeft)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: .control, action: #selector(forwardCtrlRight)),
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: .control, action: #selector(forwardCtrlUp)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: .control, action: #selector(forwardCtrlDown)),
        ]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands + (super.keyCommands ?? [])
    }

    @objc private func forwardCmdTab() { onHardwareChord?(48, [.command]) }
    @objc private func forwardCmdSpace() { onHardwareChord?(49, [.command]) }
    @objc private func forwardEscape() { onHardwareChord?(53, []) }
    @objc private func forwardCtrlLeft() { onHardwareChord?(123, [.control]) }
    @objc private func forwardCtrlRight() { onHardwareChord?(124, [.control]) }
    @objc private func forwardCtrlUp() { onHardwareChord?(126, [.control]) }
    @objc private func forwardCtrlDown() { onHardwareChord?(125, [.control]) }
}

private extension UITextView {
    @objc func insertComposerText(_ text: Any?) {
        if let text = text as? String { insertText(text) }
    }

    /// The last word's correction normally waits for a space; Send counts as finishing the word.
    @objc func acceptPendingAutocorrection() {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.selectionDidChange(self)
    }
}

/// A plain `UITextView`, because SwiftUI's field can't turn off smart quotes (they break code and
/// commands on the Mac), forward iPad hardware chords, or hand a single key press to the Mac while
/// a modifier is latched.
private struct ControlComposerTextView: UIViewRepresentable {
    @Binding var text: String
    let isPaper: Bool
    let isCodeMode: Bool
    let maxLines: Int
    let onLatchedInput: (String) -> Bool
    var onTextViewReady: ((ControlComposerUITextView) -> Void)? = nil
    var onHardwareChord: ((UInt16, KeyboardModifierFlags) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ControlComposerUITextView {
        let view = ControlComposerUITextView()
        view.delegate = context.coordinator
        view.text = text
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.onHardwareChord = onHardwareChord
        applyAppearance(to: view)
        view.accessibilityLabel = String(localized: "Text to send")
        view.accessibilityIdentifier = "control.composer.field"
        DispatchQueue.main.async {
            onTextViewReady?(view)
            view.becomeFirstResponder()
        }
        return view
    }

    func updateUIView(_ view: ControlComposerUITextView, context: Context) {
        context.coordinator.parent = self
        view.onHardwareChord = onHardwareChord
        applyAppearance(to: view)
        // Never overwrite text while IME / dead-key composition is active.
        if view.markedTextRange == nil && view.text != text {
            view.text = text
        }
    }

    private func applyAppearance(to view: ControlComposerUITextView) {
        let desiredColor = UIColor(isPaper ? ControlPaper.ink : .white)
        if view.textColor != desiredColor { view.textColor = desiredColor }
        let desiredTint = UIColor(ControlDesign.primary)
        if view.tintColor != desiredTint { view.tintColor = desiredTint }
        let desiredKeyboard: UIKeyboardAppearance = isPaper ? .light : .dark
        if view.keyboardAppearance != desiredKeyboard { view.keyboardAppearance = desiredKeyboard }
        let desiredAutocorrect: UITextAutocorrectionType = isCodeMode ? .no : .default
        let desiredAutocap: UITextAutocapitalizationType = isCodeMode ? .none : .sentences
        let desiredSpellCheck: UITextSpellCheckingType = isCodeMode ? .no : .default
        if view.autocorrectionType != desiredAutocorrect
            || view.autocapitalizationType != desiredAutocap
            || view.spellCheckingType != desiredSpellCheck {
            view.autocorrectionType = desiredAutocorrect
            view.autocapitalizationType = desiredAutocap
            view.spellCheckingType = desiredSpellCheck
            view.reloadInputViews()
        }
        let bodyFont = UIFont.preferredFont(forTextStyle: .body)
        view.font = isCodeMode
            ? UIFont.monospacedSystemFont(ofSize: bodyFont.pointSize, weight: .regular)
            : bodyFont
    }

    static func dismantleUIView(_ view: ControlComposerUITextView, coordinator: Coordinator) {
        view.resignFirstResponder()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ControlComposerUITextView, context: Context) -> CGSize? {
        // Grows with the draft up to `maxLines`, then scrolls.
        let width = proposal.replacingUnspecifiedDimensions().width
        let line = uiView.font.map { $0.lineHeight + max($0.leading, 0) } ?? 22
        let content = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let limit = (line * CGFloat(maxLines)).rounded(.up)
        let height = min(max(content, line).rounded(.up), limit)
        if context.coordinator.height != height {
            context.coordinator.height = height
            // The scroll position from the old height would cut off a line.
            DispatchQueue.main.async {
                uiView.setContentOffset(.zero, animated: false)
                if content > limit { uiView.scrollRangeToVisible(uiView.selectedRange) }
            }
        }
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ControlComposerTextView
        var height: CGFloat = 0

        init(_ parent: ControlComposerTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            // Do not intercept IME / dead-key composition candidates as latched shortcuts.
            guard textView.markedTextRange == nil else { return true }
            return !parent.onLatchedInput(text)
        }
    }
}

// MARK: - Full-Screen Trackpad-Only Overlay

/// Dedicated full-bleed Magic Trackpad surface that takes over the entire screen so you can
/// drive your Mac while looking at its physical monitor or TV. Supports 1-finger pointer,
/// tap/double-tap click, 2-finger scroll & right-click, 3-finger Mission Control & Spaces,
/// and long-press drag.
struct ControlFullScreenTrackpadOverlay: View {
    let macName: String
    let sensitivity: Double
    let appliesFullAcceleration: Bool
    let onMoveDelta: (Double, Double) -> Void
    let onLeftClick: () -> Void
    let onDoubleClick: () -> Void
    let onRightClick: () -> Void
    let onMiddleClick: () -> Void
    let onScroll: (Double, Double) -> Void
    let onDragStart: () -> Void
    let onDragEnd: () -> Void
    let onThreeFingerSwipe: (UISwipeGestureRecognizer.Direction) -> Void
    let onDismiss: () -> Void

    @AppStorage(ControlKeyboardTheme.storageKey) private var pickedTheme = ControlKeyboardTheme.vampStudio
    @Environment(\.isPaper) private var isPaper
    private var keyboardTheme: ControlKeyboardTheme { isPaper ? .paper : pickedTheme }
    @AppStorage(ControlTrackpadSpeed.storageKey) private var trackpadSpeed = ControlTrackpadSpeed.normal

    var body: some View {
        ControlDeckTrackpadWell(
            theme: keyboardTheme,
            sensitivity: sensitivity * trackpadSpeed.multiplier,
            appliesFullAcceleration: appliesFullAcceleration,
            isCompact: false,
            fillsHeight: true,
            fixedHeight: nil,
            onMoveDelta: onMoveDelta,
            onLeftClick: onLeftClick,
            onDoubleClick: onDoubleClick,
            onRightClick: onRightClick,
            onMiddleClick: onMiddleClick,
            onScroll: onScroll,
            onDragStart: onDragStart,
            onDragEnd: onDragEnd,
            onThreeFingerSwipe: onThreeFingerSwipe
        )
        .clipShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
        .padding(.horizontal, ControlDesign.gap)
        .padding(.bottom, ControlDesign.gap)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: ControlDesign.gap) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.and.hand.point.up.left")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ControlDesign.primary)
                    Text(macName)
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(ControlDesign.chrome)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button {
                    AppHaptics.selection()
                    onDismiss()
                } label: {
                    Label("Exit Trackpad", systemImage: "xmark")
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(ControlDesign.chrome)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background(ControlDesign.chrome.opacity(0.14), in: Capsule())
                }
                .buttonStyle(ControlPressStyle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(ControlDesign.chromeGround(0.55), in: Capsule())
            .controlGlass(radius: 24, interactive: true, emphasis: .control)
            .padding(.horizontal, ControlDesign.gutter)
            .padding(.top, 6)
        }
        .background { if isPaper { ControlPaper() } else { ControlDesign.canvas.ignoresSafeArea() } }
        .preferredColorScheme(isPaper ? .light : .dark)
    }
}

/// Observes keyboard frame changes relative to this view's own `UIWindow` bounds,
/// avoiding deprecated `UIScreen.main` and remaining accurate in iPad Split View,
/// Slide Over, Stage Manager, and foldable multi-window scenes.
private struct ControlKeyboardHeightObserver: UIViewRepresentable {
    var onHeightChange: (CGFloat) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onHeightChange = onHeightChange
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        uiView.onHeightChange = onHeightChange
    }

    final class ObserverView: UIView {
        var onHeightChange: ((CGFloat) -> Void)?
        private var tokens: [NSObjectProtocol] = []

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            let center = NotificationCenter.default
            tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
                guard let self,
                      let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                MainActor.assumeIsolated {
                    self.report(keyboardScreenFrame: frame)
                }
            })
            tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.onHeightChange?(0)
                }
            })
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        deinit {
            tokens.forEach(NotificationCenter.default.removeObserver)
        }

        private func report(keyboardScreenFrame: CGRect) {
            guard let window else { return }
            let frameInWindow = window.convert(keyboardScreenFrame, from: nil)
            let overlap = window.bounds.intersection(frameInWindow)
            let isDocked = !overlap.isNull && frameInWindow.maxY >= window.bounds.maxY - 1
            onHeightChange?(isDocked ? max(0, overlap.height) : 0)
        }
    }
}
#endif
