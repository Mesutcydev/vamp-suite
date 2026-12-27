import SwiftUI
import SharedModels
import SharedUtilities
#if canImport(UIKit) && !os(macOS)
import UIKit
#endif

struct KeyboardOverlayView: View {
    @ObservedObject var interactionVM: RemoteInteractionViewModel
    let onDismiss: () -> Void
    var onVoiceInput: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var textInput: String = ""
    @State private var activeModifiers: KeyboardModifierFlags = []
    @State private var draftFeedback: String?
    @FocusState private var isTextFieldFocused: Bool

    private var isPaper: Bool { colorScheme == .light }
    private var paperSheet: Color { Color(red: 0.96, green: 0.95, blue: 0.92) }
    private var paperInk: Color { Color(red: 0.08, green: 0.08, blue: 0.08) }
    private var paperPrimary: Color { Color(red: 0.14, green: 0.14, blue: 0.16) }
    private var paperCaution: Color { Color(red: 0.72, green: 0.42, blue: 0.04) }

    private var surfaceFill: Color { isPaper ? paperSheet.opacity(0.98) : PR.card.opacity(0.96) }
    private var fieldFill: Color { isPaper ? Color.white : PR.cardHi }
    private var keyFill: Color { isPaper ? Color.white : PR.bg2 }
    private var borderColor: Color { isPaper ? paperInk.opacity(0.24) : PR.border }
    private var borderStrong: Color { isPaper ? paperInk.opacity(0.45) : PR.borderHi }
    private var inkPrimary: Color { isPaper ? paperInk : PR.fg }
    private var inkSecondary: Color { isPaper ? paperInk.opacity(0.75) : PR.fg2 }
    private var inkMuted: Color { isPaper ? paperInk.opacity(0.55) : PR.dim }
    private var accentColor: Color { isPaper ? paperPrimary : PR.accent }
    private var accentInk: Color { isPaper ? .white : PR.bg }
    private var inputBlocked: Bool { interactionVM.sessionMode.blocksRemoteInput }

    var body: some View {
        VStack(spacing: 8) {
            header
            if inputBlocked {
                Label("View Only is on. Remote keyboard input is paused.", systemImage: "eye")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(inkSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else {
                composer
                if let draftFeedback {
                    Text(draftFeedback)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(paperCaution)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                ViewThatFits(in: .vertical) {
                    VStack(spacing: 8) {
                        quickActions
                        shortcutRow
                        modifierRow
                        keyRow
                        helper
                    }
                    VStack(spacing: 8) {
                        quickActions
                        modifierRow
                        keyRow
                    }
                    VStack(spacing: 8) {
                        modifierRow
                        keyRow
                    }
                    keyRow
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(borderStrong, lineWidth: isPaper ? 1.2 : 1)
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .onAppear {
            if !inputBlocked {
                refocusTextField()
            }
        }
        .onDisappear {
            isTextFieldFocused = false
            activeModifiers = []
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                activeModifiers = []
            }
        }
        .onChange(of: inputBlocked) { _, blocked in
            if blocked {
                activeModifiers = []
                dismissSystemKeyboard()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Capsule()
                .fill(borderStrong)
                .frame(width: 28, height: 4)
                .accessibilityHidden(true)

            Text("keyboard")
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundColor(inkPrimary)

            Spacer()

            if !inputBlocked {
                headerChip("focus") {
                    refocusTextField()
                }
                headerChip("hide kb") {
                    dismissSystemKeyboard()
                }
            }

            Button {
                activeModifiers = []
                dismissSystemKeyboard()
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(inkPrimary)
                    .frame(width: 28, height: 28)
                    .background(keyFill, in: Circle())
                    .overlay(Circle().strokeBorder(borderColor))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close keyboard")
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("type and send", text: $textInput)
                .font(.system(size: 15, weight: .regular, design: .monospaced))
                .foregroundColor(inkPrimary)
                .tint(accentColor)
                .focused($isTextFieldFocused)
                .submitLabel(.send)
#if os(iOS)
                .textInputAutocapitalization(.never)
#endif
                .autocorrectionDisabled()
                .onSubmit {
                    sendText()
                }
                .onChange(of: textInput) { _, _ in
                    if draftFeedback != nil { draftFeedback = nil }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(fieldFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isPaper ? 1.0 : 0.8)
                )

            Button {
                sendText()
            } label: {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(textInput.isEmpty ? inkMuted : accentInk)
                    .frame(width: 40, height: 40)
                    .background(textInput.isEmpty ? keyFill : accentColor, in: Circle())
                    .overlay(Circle().strokeBorder(textInput.isEmpty ? borderColor : accentColor.opacity(0.45)))
            }
            .buttonStyle(.plain)
            .disabled(textInput.isEmpty)
        }
    }

    private var quickActions: some View {
        HStack(spacing: 7) {
            rowButton("paste", icon: "doc.on.clipboard") { pasteClipboard() }
            rowButton("backspace", icon: "delete.left") { tapSpecialKey(51) }
            rowButton("return", icon: "return") { tapSpecialKey(36) }
            rowButton("space", icon: "space") { sendLiteralText(" ") }
            if onVoiceInput != nil {
                voiceMicButton
            }
        }
    }

    private var voiceMicButton: some View {
        Button {
            dismissSystemKeyboard()
            onVoiceInput?()
        } label: {
            Image(systemName: "mic.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(accentInk)
                .frame(width: 40, height: 36)
                .background(accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(accentColor.opacity(0.45)))
        }
        .buttonStyle(.plain)
    }

    private var shortcutRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                shortcutChip("⌘C copy") { tapCombo(8, [.command]) }
                shortcutChip("⌘V paste") { tapCombo(9, [.command]) }
                shortcutChip("⌘A all") { tapCombo(0, [.command]) }
                shortcutChip("⌘Z undo") { tapCombo(6, [.command]) }
                shortcutChip("⌘⇧3 shot") { tapCombo(20, [.command, .shift]) }
                shortcutChip("⌘⇧4 area") { tapCombo(21, [.command, .shift]) }
                shortcutChip("⌘␣ spotlight") { tapCombo(49, [.command]) }
                shortcutChip("⌘⇥ switch") { tapCombo(48, [.command]) }
            }
        }
    }

    private func shortcutChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(inkPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(keyFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(borderColor))
        }
        .buttonStyle(.plain)
    }

    /// Sends a complete key press with explicit modifiers (down+up), independent
    /// of the latched modifier row.
    private func tapCombo(_ keyCode: UInt16, _ modifiers: KeyboardModifierFlags) {
        guard !inputBlocked else { return }
        interactionVM.sendKey(keyCode: keyCode, action: .down, modifiers: modifiers)
        interactionVM.sendKey(keyCode: keyCode, action: .up, modifiers: modifiers)
    }

    private var modifierRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                modifierKey("cmd", flag: .command)
                modifierKey("shift", flag: .shift)
                modifierKey("opt", flag: .option)
                modifierKey("ctrl", flag: .control)
                modifierKey("fn", flag: .function)
            }
        }
    }

    private var keyRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                keyButton("esc", keyCode: 53)
                keyButton("tab", keyCode: 48)
                keyButton("del", keyCode: 51)
                keyButton("<-", keyCode: 123)
                keyButton("->", keyCode: 124)
                keyButton("up", keyCode: 126)
                keyButton("down", keyCode: 125)
                keyButton("f1", keyCode: 122)
                keyButton("f2", keyCode: 120)
                keyButton("f3", keyCode: 99)
                keyButton("f4", keyCode: 118)
            }
        }
    }

    private var helper: some View {
        Text("modifiers apply to the next key, then release · cmd + typed letter sends the combo")
            .font(.system(size: 11, weight: .regular, design: .monospaced))
            .foregroundColor(inkMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headerChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(inkSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(keyFill, in: Capsule())
                .overlay(Capsule().strokeBorder(borderColor))
        }
        .buttonStyle(.plain)
    }

    private func rowButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(inkSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(keyFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(borderColor))
        }
        .buttonStyle(.plain)
    }

    private func modifierKey(_ title: String, flag: KeyboardModifierFlags) -> some View {
        let isActive = activeModifiers.contains(flag)

        return Button {
            guard !inputBlocked else { return }
            if isActive {
                activeModifiers.remove(flag)
            } else {
                activeModifiers.insert(flag)
            }
            // Do not force-refocus the text field when latching modifiers for a non-text key.
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(isActive ? accentInk : inkSecondary)
                .frame(minWidth: 52)
                .padding(.vertical, 9)
                .background(isActive ? accentColor : keyFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(isActive ? accentColor.opacity(0.45) : borderColor)
                )
        }
        .buttonStyle(.plain)
    }

    private func keyButton(_ title: String, keyCode: UInt16) -> some View {
        Button {
            tapSpecialKey(keyCode)
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(inkPrimary)
                .frame(minWidth: 46)
                .padding(.vertical, 9)
                .background(keyFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(borderColor))
        }
        .buttonStyle(.plain)
    }

    private func sendText() {
        guard !inputBlocked, !textInput.isEmpty else { return }
        let payload = textInput
        // With modifiers latched, a single typed character becomes a key combo
        // (cmd + "c" → ⌘C) instead of literal text — like a hardware keyboard.
        if !activeModifiers.isEmpty,
           payload.count == 1,
           let character = payload.lowercased().first,
           let keyCode = Self.characterKeyCodes[character] {
            tapSpecialKey(keyCode)
            textInput = ""
            draftFeedback = nil
            return
        }
        if sendPreparedDraft(payload) {
            textInput = ""
            refocusTextField()
        }
    }

    private func sendLiteralText(_ payload: String) {
        guard !inputBlocked else { return }
        _ = sendPreparedDraft(payload)
    }

    @discardableResult
    private func sendPreparedDraft(_ payload: String) -> Bool {
        switch ComposedDraft.prepare(payload) {
        case .empty:
            return false
        case .emptyAfterStripping:
            draftFeedback = "Text contained only unsupported control characters and wasn’t sent."
            return false
        case .ready(let steps, let stripped):
            for step in steps {
                if let chunk = step {
                    interactionVM.sendText(chunk)
                } else {
                    interactionVM.sendKey(keyCode: 36, action: .down, modifiers: [])
                    interactionVM.sendKey(keyCode: 36, action: .up, modifiers: [])
                }
            }
            draftFeedback = stripped > 0
                ? "Sent (\(stripped) unsupported control character\(stripped == 1 ? "" : "s") removed)."
                : nil
            return true
        }
    }

    private func tapSpecialKey(_ keyCode: UInt16) {
        guard !inputBlocked else { return }
        interactionVM.sendKey(
            keyCode: keyCode,
            action: .down,
            modifiers: activeModifiers
        )
        interactionVM.sendKey(
            keyCode: keyCode,
            action: .up,
            modifiers: activeModifiers
        )
        // One-shot modifiers (industry standard on mobile remotes): the latched
        // modifiers apply to the next key only, then release automatically.
        activeModifiers = []
        // Don't refocus the text field on non-text special keys.
    }

    /// ANSI virtual key codes for characters, so modifier combos can be typed
    /// from the composer (cmd + "t" → ⌘T).
    private static let characterKeyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
        "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
        "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47
    ]

    private func refocusTextField() {
        guard !inputBlocked else { return }
        DispatchQueue.main.async {
            isTextFieldFocused = true
        }
    }

    private func dismissSystemKeyboard() {
        isTextFieldFocused = false
        #if canImport(UIKit) && !os(macOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    private func pasteClipboard() {
        guard !inputBlocked else { return }
        #if canImport(UIKit) && !os(macOS)
        if let clipboardText = UIPasteboard.general.string, !clipboardText.isEmpty {
            _ = sendPreparedDraft(clipboardText)
        }
        #endif
    }
}
