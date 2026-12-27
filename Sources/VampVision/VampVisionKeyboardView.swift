import SharedModels
import SwiftUI

/// Keyboard sheet for the spatial window. Text is forwarded as literal text
/// (split into supported runs), while special keys and latched modifiers are
/// forwarded as macOS virtual key codes.
struct VampVisionKeyboardView: View {
    @EnvironmentObject private var store: VampVisionSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var draft: String = ""
    @State private var activeModifiers: KeyboardModifierFlags = []
    @FocusState private var isFieldFocused: Bool

    private var inputBlocked: Bool { !store.isInputEnabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Keyboard", systemImage: "keyboard")
                    .font(.headline)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close keyboard")
            }

            if inputBlocked {
                Label("Control is off. Turn on Control for this window to type into the Mac.", systemImage: "eye")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    TextField("Type to the Mac…", text: $draft)
                        .focused($isFieldFocused)
                        .autocorrectionDisabled(true)
                        .onSubmit { sendDraft() }
                    Button("Send") { sendDraft() }
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.isEmpty)
                }

                HStack(spacing: 8) {
                    modifierButton("⌘", .command)
                    modifierButton("⇧", .shift)
                    modifierButton("⌥", .option)
                    modifierButton("⌃", .control)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        keyButton("esc", keyCode: 53)
                        keyButton("tab", keyCode: 48)
                        keyButton("del", keyCode: 51)
                        keyButton("return", keyCode: 36)
                    }
                    HStack(spacing: 8) {
                        keyButton("←", keyCode: 123)
                        keyButton("↑", keyCode: 126)
                        keyButton("↓", keyCode: 125)
                        keyButton("→", keyCode: 124)
                    }
                }

                Text("Latched modifiers apply to the next key or single-character send. Hardware keys are forwarded while the window surface is focused.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let error = store.inputError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(22)
        .frame(minWidth: 420, maxWidth: 520)
        .onAppear {
            if !inputBlocked { isFieldFocused = true }
        }
    }

    private func modifierButton(_ title: String, _ flag: KeyboardModifierFlags) -> some View {
        let isOn = activeModifiers.contains(flag)
        return Button(title) {
            activeModifiers = KeyboardModifierFlags(
                rawValue: activeModifiers.rawValue ^ flag.rawValue
            )
        }
        .buttonStyle(.bordered)
        .tint(isOn ? .accentColor : .secondary)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func keyButton(_ title: String, keyCode: UInt16) -> some View {
        Button(title) {
            tapSpecialKey(keyCode)
        }
        .buttonStyle(.bordered)
    }

    private func tapSpecialKey(_ keyCode: UInt16) {
        guard !inputBlocked else { return }
        store.sendSpecialKey(keyCode, modifiers: activeModifiers)
        activeModifiers = []
    }

    private func sendDraft() {
        guard !inputBlocked else { return }
        let payload = draft
        guard !payload.isEmpty else { return }
        // A single character with latched modifiers becomes a real key combo
        // (⌘C, ⇧Tab) instead of literal text.
        if activeModifiers != [],
           payload.count == 1,
           let character = payload.lowercased().first,
           let keyCode = VampVisionKeyCodes.characterKeyCodes[character] {
            store.sendSpecialKey(keyCode, modifiers: activeModifiers)
            activeModifiers = []
            draft = ""
            return
        }
        store.sendTextInput(payload)
        draft = ""
        isFieldFocused = true
    }
}
