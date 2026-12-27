import CoreGraphics
import SharedModels
import SwiftUI

/// Dedicated spatial window scene rendering one streamed macOS application window.
/// When control is explicitly enabled it forwards pointer and keyboard input; when
/// disabled the scene stays a read-only viewer.
struct VampVisionSpatialWindowView: View {
    @EnvironmentObject private var store: VampVisionSessionStore
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var showsKeyboard = false
    @State private var surfaceSize: CGSize = .zero
    @FocusState private var surfaceFocused: Bool

    let target: VampVisionWindowTarget?

    private var isActiveTarget: Bool {
        guard let target else { return false }
        return store.activeWindowTarget?.id == target.id
    }

    private var inputActive: Bool {
        isActiveTarget && store.isInputEnabled && !store.hostBlocksInput
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.85)

                if let target {
                    if isActiveTarget, let frame = store.latestFrameImage {
                        Image(decorative: frame, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 14) {
                            Image(systemName: "macwindow")
                                .font(.system(size: 44))
                                .foregroundStyle(.secondary)
                            Text(target.displayTitle)
                                .font(.title2.weight(.semibold))
                            Text(isActiveTarget
                                 ? "Waiting for video frames from \(target.hostName)…"
                                 : "Window paused while another spatial window is active.")
                                .foregroundStyle(.secondary)
                            if !isActiveTarget {
                                Button("Focus Stream Here") {
                                    store.focusSpatialTarget(target)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(32)
                    }
                } else {
                    ContentUnavailableView(
                        "No Window Target",
                        systemImage: "macwindow.badge.plus",
                        description: Text("Open a Mac application window from the Vamp Vision hub.")
                    )
                }

                if inputActive {
                    inputSurface
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .focusable(inputActive)
            .focused($surfaceFocused)
            .onKeyPress(phases: [.down, .repeat, .up]) { press in
                handleKeyPress(press)
            }
            .onAppear {
                updateSurfaceSize(proxy.size)
            }
            .onChange(of: proxy.size) { _, newSize in
                updateSurfaceSize(newSize)
            }
            .onChange(of: store.isInputEnabled) { _, enabled in
                if !enabled {
                    showsKeyboard = false
                    surfaceFocused = false
                }
            }
        }
        .onAppear {
            if let target, store.connectionState.isConnected {
                store.focusSpatialTarget(target)
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom)) {
            ornament
        }
        .sheet(isPresented: $showsKeyboard) {
            VampVisionKeyboardView()
                .environmentObject(store)
        }
    }

    // MARK: - Input Surface

    private var inputSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(tapGesture)
            .simultaneousGesture(dragGesture)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    store.pointerMoved(at: location)
                case .ended:
                    store.pointerEnded()
                }
            }
    }

    private var tapGesture: some Gesture {
        let doubleTap = SpatialTapGesture(count: 2)
        let singleTap = SpatialTapGesture(count: 1)
        return doubleTap.exclusively(before: singleTap).onEnded { value in
            switch value {
            case .first(let doubleValue):
                surfaceFocused = true
                store.doubleClick(at: doubleValue.location)
            case .second(let singleValue):
                surfaceFocused = true
                store.click(at: singleValue.location)
            }
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                store.pointerMoved(at: value.location)
            }
            .onEnded { value in
                store.pointerMoved(at: value.location)
                store.pointerEnded()
            }
    }

    private func updateSurfaceSize(_ size: CGSize) {
        guard size != surfaceSize else { return }
        surfaceSize = size
        store.updateInputViewSize(size)
    }

    // MARK: - Hardware Keyboard

    private static let specialKeys: Set<KeyEquivalent> = [
        .return, .tab, .delete, .deleteForward, .escape,
        .upArrow, .downArrow, .leftArrow, .rightArrow,
        .home, .end, .pageUp, .pageDown, .clear
    ]

    private func macKeyCode(for press: KeyPress) -> UInt16? {
        switch press.key {
        case .return: return 36
        case .tab: return 48
        case .delete: return 51
        case .deleteForward: return 117
        case .escape: return 53
        case .upArrow: return 126
        case .downArrow: return 125
        case .leftArrow: return 123
        case .rightArrow: return 124
        case .home: return 115
        case .end: return 119
        case .pageUp: return 116
        case .pageDown: return 121
        case .clear: return 71
        default: break
        }
        if press.characters.count == 1,
           let character = press.characters.lowercased().first {
            return VampVisionKeyCodes.characterKeyCodes[character]
        }
        return nil
    }

    private func modifierFlags(from modifiers: EventModifiers) -> KeyboardModifierFlags {
        var flags: KeyboardModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard inputActive else { return .ignored }

        // Leave standard window-management shortcuts (⌘W, ⌘Q, ⌘H, ⌘M) to visionOS.
        if press.modifiers.contains(.command),
           let character = press.characters.lowercased().first,
           ["w", "q", "h", "m"].contains(character) {
            return .ignored
        }

        let flags = modifierFlags(from: press.modifiers)
        let hasKeyComboModifier = press.modifiers.contains(.command)
            || press.modifiers.contains(.control)
            || press.modifiers.contains(.option)
        let isKeyUp = press.phase.contains(.up)

        if Self.specialKeys.contains(press.key) || hasKeyComboModifier {
            guard let keyCode = macKeyCode(for: press) else { return .ignored }
            if isKeyUp {
                store.sendKeyUp(keyCode, modifiers: flags)
            } else {
                store.sendKeyDown(keyCode, modifiers: flags)
            }
            return .handled
        }

        if !isKeyUp, !press.characters.isEmpty {
            store.sendTextInput(press.characters)
            return .handled
        }
        return .ignored
    }

    // MARK: - Ornament

    @ViewBuilder
    private var ornament: some View {
        if let target {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.displayTitle)
                        .font(.headline)
                    Text(target.hostName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()
                    .frame(height: 22)

                if !isActiveTarget {
                    Button {
                        store.focusSpatialTarget(target)
                    } label: {
                        Label("Focus", systemImage: "play.fill")
                    }
                }

                if isActiveTarget {
                    Button {
                        store.toggleInput()
                    } label: {
                        Label(
                            store.isInputEnabled ? "Control On" : "View Only",
                            systemImage: store.isInputEnabled ? "cursorarrow.click.2" : "eye"
                        )
                    }
                    .disabled(!store.isInputEnabled && !store.canEnableInput)
                    .accessibilityHint(store.isInputEnabled
                        ? "Turns pointer and keyboard forwarding off."
                        : "Turns pointer and keyboard forwarding on for this window.")

                    if store.isInputEnabled {
                        Button {
                            store.rightClick()
                        } label: {
                            Label("Right-click", systemImage: "cursorarrow.click")
                        }

                        Button {
                            store.toggleDragLock()
                        } label: {
                            Label(
                                store.isDragLocked ? "Release Drag" : "Drag",
                                systemImage: "hand.draw"
                            )
                        }

                        Button {
                            showsKeyboard = true
                        } label: {
                            Label("Keyboard", systemImage: "keyboard")
                        }

                        Menu {
                            Button {
                                store.scrollByLines(3)
                            } label: {
                                Label("Scroll Up", systemImage: "chevron.up")
                            }
                            Button {
                                store.scrollByLines(-3)
                            } label: {
                                Label("Scroll Down", systemImage: "chevron.down")
                            }
                        } label: {
                            Label("Scroll", systemImage: "scroll")
                        }
                    }
                }

                Button {
                    store.requestKeyframe()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }

                Button(role: .destructive) {
                    dismissWindow()
                } label: {
                    Label("Close", systemImage: "xmark")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassBackgroundEffect()
        }
    }
}
