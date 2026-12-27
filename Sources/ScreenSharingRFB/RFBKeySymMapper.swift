import Foundation
import SharedModels

/// Maps macOS virtual key codes, modifier flags, and Unicode text to X11 keysyms
/// understood by macOS Screen Sharing (`screensharingd`) and standard VNC servers.
public enum RFBKeySymMapper {
    // Standard X11 modifier keysyms
    public static let shiftLeft: UInt32 = 0xFFE1
    public static let shiftRight: UInt32 = 0xFFE2
    public static let controlLeft: UInt32 = 0xFFE3
    public static let controlRight: UInt32 = 0xFFE4
    public static let capsLock: UInt32 = 0xFFE5
    public static let optionLeft: UInt32 = 0xFFE9     // Alt_L -> macOS Option (⌥)
    public static let optionRight: UInt32 = 0xFFEA    // Alt_R -> macOS Right Option (⌥)
    public static let commandLeft: UInt32 = 0xFFEB    // Super_L -> macOS Command (⌘)
    public static let commandRight: UInt32 = 0xFFEC   // Super_R -> macOS Right Command (⌘)

    // Common X11 navigation and control keysyms
    public static let backSpace: UInt32 = 0xFF08
    public static let tab: UInt32 = 0xFF09
    public static let returnKey: UInt32 = 0xFF0D
    public static let escape: UInt32 = 0xFF1B
    public static let home: UInt32 = 0xFF50
    public static let leftArrow: UInt32 = 0xFF51
    public static let upArrow: UInt32 = 0xFF52
    public static let rightArrow: UInt32 = 0xFF53
    public static let downArrow: UInt32 = 0xFF54
    public static let pageUp: UInt32 = 0xFF55
    public static let pageDown: UInt32 = 0xFF56
    public static let end: UInt32 = 0xFF57
    public static let forwardDelete: UInt32 = 0xFFFF

    /// Converts `KeyboardModifierFlags` into ordered X11 modifier keysyms.
    public static func modifierKeySyms(for flags: KeyboardModifierFlags) -> [UInt32] {
        var syms: [UInt32] = []
        if flags.contains(.control) { syms.append(controlLeft) }
        if flags.contains(.option) { syms.append(optionLeft) }
        if flags.contains(.shift) { syms.append(shiftLeft) }
        if flags.contains(.command) { syms.append(commandLeft) }
        return syms
    }

    /// Maps a Unicode scalar to an X11 keysym (Latin-1 direct, Unicode `0x01000000 | scalar`).
    public static func keySym(for scalar: UnicodeScalar) -> UInt32? {
        switch scalar.value {
        case 0x08, 0x7F: return backSpace
        case 0x09: return tab
        case 0x0A, 0x0D: return returnKey
        case 0x1B: return escape
        case 0x20...0x7E, 0xA0...0xFF:
            return scalar.value
        default:
            guard scalar.value >= 0x100 && scalar.value <= 0x10FFFF else { return nil }
            return 0x0100_0000 | scalar.value
        }
    }

    /// Maps a macOS virtual key code (Carbon `kVK_*`, matching Vamp's Bluetooth & Keyboard overlays)
    /// to an X11 keysym, accounting for `.shift` when typing ASCII symbols/uppercase letters.
    public static func keySym(forMacKeyCode keyCode: UInt16, shifted: Bool = false) -> UInt32? {
        if let shiftedSym = shifted ? shiftedMacKeyMap[keyCode] : nil {
            return shiftedSym
        }
        return macKeyCodeMap[keyCode]
    }

    private static let shiftedMacKeyMap: [UInt16: UInt32] = [
        // Letters A-Z
        0: 0x41, 11: 0x42, 8: 0x43, 2: 0x44, 14: 0x45, 3: 0x46, 5: 0x47,
        4: 0x48, 34: 0x49, 38: 0x4A, 40: 0x4B, 37: 0x4C, 46: 0x4D, 45: 0x4E,
        31: 0x4F, 35: 0x50, 12: 0x51, 15: 0x52, 1: 0x53, 17: 0x54, 32: 0x55,
        9: 0x56, 13: 0x57, 7: 0x58, 16: 0x59, 6: 0x5A,
        // Number row symbols
        18: 0x21, // !
        19: 0x40, // @
        20: 0x23, // #
        21: 0x24, // $
        23: 0x25, // %
        22: 0x5E, // ^
        26: 0x26, // &
        28: 0x2A, // *
        25: 0x28, // (
        29: 0x29, // )
        // Punctuation
        27: 0x5F, // _
        24: 0x2B, // +
        33: 0x7B, // {
        30: 0x7D, // }
        42: 0x7C, // |
        41: 0x3A, // :
        39: 0x22, // "
        43: 0x3C, // <
        47: 0x3E, // >
        44: 0x3F, // ?
        50: 0x7E  // ~
    ]

    private static let macKeyCodeMap: [UInt16: UInt32] = [
        // Letters a-z
        0: 0x61, 11: 0x62, 8: 0x63, 2: 0x64, 14: 0x65, 3: 0x66, 5: 0x67,
        4: 0x68, 34: 0x69, 38: 0x6A, 40: 0x6B, 37: 0x6C, 46: 0x6D, 45: 0x6E,
        31: 0x6F, 35: 0x70, 12: 0x71, 15: 0x72, 1: 0x73, 17: 0x74, 32: 0x75,
        9: 0x76, 13: 0x77, 7: 0x78, 16: 0x79, 6: 0x7A,
        // Numbers 0-9
        29: 0x30, 18: 0x31, 19: 0x32, 20: 0x33, 21: 0x34,
        23: 0x35, 22: 0x36, 26: 0x37, 28: 0x38, 25: 0x39,
        // Punctuation
        27: 0x2D, // -
        24: 0x3D, // =
        33: 0x5B, // [
        30: 0x5D, // ]
        42: 0x5C, // \
        41: 0x3B, // ;
        39: 0x27, // '
        43: 0x2C, // ,
        47: 0x2E, // .
        44: 0x2F, // /
        50: 0x60, // `
        // Whitespace & control
        36: returnKey,
        48: tab,
        49: 0x20, // Space
        51: backSpace,
        53: escape,
        117: forwardDelete,
        // Navigation
        115: home,
        119: end,
        116: pageUp,
        121: pageDown,
        123: leftArrow,
        124: rightArrow,
        125: downArrow,
        126: upArrow,
        // Function keys F1-F12
        122: 0xFFBE,
        120: 0xFFBF,
        99: 0xFFC0,
        118: 0xFFC1,
        96: 0xFFC2,
        97: 0xFFC3,
        98: 0xFFC4,
        100: 0xFFC5,
        101: 0xFFC6,
        109: 0xFFC7,
        103: 0xFFC8,
        111: 0xFFC9,
        // Modifiers & Caps Lock
        54: commandRight,
        55: commandLeft,
        56: shiftLeft,
        57: capsLock,
        58: optionLeft,
        59: controlLeft,
        60: shiftRight,
        61: optionRight,
        62: controlRight
    ]
}

/// Remembers what each held key pressed on the remote Mac, so letting go releases exactly that.
/// Working it out again from the modifiers at release time left Shift (or ⌘) stuck down whenever
/// it came up before the letter, which is how most people type.
struct RFBHeldKeys {
    private var held: [UInt16: (sym: UInt32, modifiers: [UInt32])] = [:]

    mutating func events(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags) -> [(sym: UInt32, down: Bool)] {
        guard action == .down else {
            guard let key = held.removeValue(forKey: keyCode) else { return [] }
            // Another key may still be holding the same modifier.
            let free = key.modifiers.filter { mod in !held.values.contains { $0.modifiers.contains(mod) } }
            return [(key.sym, false)] + free.reversed().map { ($0, false) }
        }
        guard let sym = RFBKeySymMapper.keySym(forMacKeyCode: keyCode, shifted: modifiers.contains(.shift)) else { return [] }
        // A repeat of a held key: press it again, but keep releasing what the first press sent.
        if let key = held[keyCode] { return [(key.sym, true)] }
        let mods = RFBKeySymMapper.modifierKeySyms(for: modifiers)
        held[keyCode] = (sym, mods)
        return mods.map { ($0, true) } + [(sym, true)]
    }

    mutating func releaseAll() -> [(sym: UInt32, down: Bool)] {
        guard !held.isEmpty else { return [] }
        var releasedKeys: [(sym: UInt32, down: Bool)] = []
        var releasedMods: [UInt32] = []
        var seenMods = Set<UInt32>()
        for key in held.values {
            releasedKeys.append((key.sym, false))
            for mod in key.modifiers.reversed() where seenMods.insert(mod).inserted {
                releasedMods.append(mod)
            }
        }
        held.removeAll()
        return releasedKeys + releasedMods.map { ($0, false) }
    }
}
