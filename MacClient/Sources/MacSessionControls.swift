import SwiftUI
import SharedModels
import SharedProtocol

struct MacKeyboardFocusHint: View {
    let readiness: MacInputReadiness
    let keyboardFocused: Bool

    var body: some View {
        if readiness == .viewOnly || (readiness == .ready && !keyboardFocused) {
            Label(readiness.message, systemImage: readiness == .viewOnly ? "eye" : "keyboard")
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .allowsHitTesting(false)
        }
    }
}

struct MacSessionAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
    var enabled = true
    var shortcut: KeyEquivalent? = nil
    let perform: () -> Void
}

/// Both transports supply only the actions they implement, in the same order.
struct MacSessionToolsMenu: View {
    let actions: [MacSessionAction]
    let canSendInput: Bool
    let sendKey: (MacRemoteShortcut) -> Void
    let showKeyboardHelp: () -> Void
    @Binding var showsStats: Bool
    @Binding var quickActionID: String

    var body: some View {
        Menu {
            ForEach(actions) { action in
                Button(action: action.perform) { Label(action.title, systemImage: action.symbol) }
                    .disabled(!action.enabled)
                    .keyboardShortcut(action.shortcut.map { KeyboardShortcut($0, modifiers: [.control, .option]) })
            }
            Divider()
            Menu("Send Key") {
                ForEach(MacRemoteShortcut.allCases) { key in
                    Button(key.title) { sendKey(key) }
                        .disabled(!canSendInput)
                        .keyboardShortcut(key == .commandTab ? KeyboardShortcut(.tab, modifiers: [.control, .option]) : nil)
                }
            }
            Button("Keyboard shortcuts…", action: showKeyboardHelp)
            Divider()
            Toggle("Show live stats", isOn: $showsStats)
            Picker("Quick action in wide windows", selection: Binding(
                get: { actions.contains(where: { $0.id == quickActionID }) ? quickActionID : "none" },
                set: { quickActionID = $0 })) {
                Text("None").tag("none")
                ForEach(actions) { action in Text(action.title).tag(action.id) }
            }
        } label: {
            Label("Tools", systemImage: "ellipsis.circle").labelStyle(.titleAndIcon)
        }
        .menuStyle(.borderlessButton)
        .font(.system(size: 12))
        .help("Session tools and remote keyboard shortcuts")
    }
}

struct MacSessionAccessButton: View {
    @Binding var viewOnly: Bool
    let readiness: MacInputReadiness
    let keyboardFocused: Bool

    /// The App Store edition never sends input, whatever the preference says.
    private var editionAllowsControl: Bool { MacDistributionPolicy.allowsRemoteChanges }
    private var showsViewOnly: Bool { viewOnly || !editionAllowsControl }

    var body: some View {
        Button { viewOnly.toggle() } label: {
            Label(showsViewOnly ? "View only" : "Control", systemImage: showsViewOnly ? "eye" : "cursorarrow.motionlines").labelStyle(.titleAndIcon)
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .disabled(!editionAllowsControl)
        .help(!editionAllowsControl ? "This edition of Vamp Control is view only"
              : (viewOnly ? "Enable remote mouse and keyboard" : "Switch to view only"))
        .accessibilityLabel("Access mode")
        .accessibilityValue(readiness.canSendInput
            ? (keyboardFocused ? "Control, keyboard on remote Mac" : "Control, keyboard on this Mac")
            : readiness.message)
    }
}

struct MacConnectionDetails: View {
    let hostName: String
    let transportConnected: Bool
    let receivingVideo: Bool
    let readiness: MacInputReadiness
    let keyboardFocused: Bool
    let unavailable: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(hostName).font(.headline)
            Label(transportConnected ? "Connected" : "Reconnecting", systemImage: "network")
            Label(receivingVideo ? "Receiving video" : "Waiting for video", systemImage: "display")
            Label(readiness.canSendInput ? "Control available" : readiness.message, systemImage: "cursorarrow")
            Text(keyboardFocused ? "Keyboard: remote Mac" : "Keyboard: this Mac")
                .foregroundStyle(.secondary)
            if !unavailable.isEmpty {
                Divider()
                Text("Unavailable for this connection").font(.subheadline.weight(.semibold))
                Text(unavailable.joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .padding(20)
        .frame(width: 300, alignment: .leading)
    }
}

struct MacKeyboardHelp: View {
    @Binding var keepsDisplayShortcutsLocal: Bool
    var systemShortcutCaptureEnabled: Binding<Bool>? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard shortcuts").font(.title2.weight(.semibold))
            Text("Click the stream to send typing and arrows to the remote Mac. Click a local field or open a sheet to type on this Mac.")
            Text("Kept on this Mac").font(.headline)
            Text("⌘Q Quit · ⌘M Minimize · ⌘H Hide · ⌘, Settings\n⌘N New Window · ⇧⌘D Disconnect\n⌃⌥S Screenshot · ⌃⌥T Terminal · ⌃⌥A Choose App · ⌃⌥⇥ Send ⌘Tab\n⌃⌥[ / ⌃⌥] Switch remote display\n⌘R Refresh hosts (outside a session)")
            Toggle("Use ⌘0 / ⌘1 / ⌘2 for local display sizing", isOn: $keepsDisplayShortcutsLocal)
            Text(keepsDisplayShortcutsLocal
                ? "⌘0 Fit · ⌘1 Fill · ⌘2 Actual Size. Saved for this connection."
                : "⌘0 / ⌘1 / ⌘2 go to the remote app while the stream is focused. Saved for this connection.")
                .font(.callout).foregroundStyle(.secondary)
            if MacDistributionPolicy.allowsRemoteChanges, let systemShortcutCaptureEnabled {
                Divider()
                Toggle("Capture system shortcuts (⌘Tab, ⌘Space, ⌃←, ⌃→)", isOn: systemShortcutCaptureEnabled)
                Text("Requires Accessibility permission on this Mac. Press ⌃⌥Esc at any time to release capture immediately.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Sent to the remote Mac").font(.headline)
            Text("Typing, arrows, and other app shortcuts such as ⌘C, ⌘V and ⌘W while the stream has focus. Shift and Option modify arrows as usual.")
            Text("macOS reserves some shortcuts before Vamp receives them. Use Tools → Send Key for Command-Tab, Command-Space and Control-arrows.")
                .foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24)
        .frame(width: 500)
    }
}

struct MacSessionQuickAction: View {
    let action: MacSessionAction
    var body: some View {
        Button(action: action.perform) { Label(action.title, systemImage: action.symbol) }
            .labelStyle(.iconOnly)
            .disabled(!action.enabled)
            .help(action.title)
    }
}

struct MacSessionQualitySettings: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: SharedModels.StreamQualityPreset
    let supportsUltra: Bool
    let isConnected: Bool
    /// What the host is actually streaming right now (dimensions from the active
    /// stream configuration, live FPS from the stats), so the preset names don't
    /// read as the only truth — the host floors and adapts quality at runtime.
    var streamDescription: String? = nil
    var supportsTextSharpness: Bool = false
    var textSharpnessEnabled: Binding<Bool>? = nil
    var supportsVirtualDisplayProfiles: Bool = false
    var selectedVirtualDisplayPreset: Binding<VirtualDisplayProfilePreset?>? = nil
    var onApplyVirtualDisplayPreset: ((VirtualDisplayProfilePreset) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Stream quality").font(.title2.weight(.semibold))
            Picker("Quality", selection: Binding(
                get: { MacStreamingQualityPolicy.sanitizedPreset(selection, supportsUltra: supportsUltra) },
                set: { selection = MacStreamingQualityPolicy.sanitizedPreset($0, supportsUltra: supportsUltra) }
            )) {
                Text("Performance — lower bandwidth").tag(SharedModels.StreamQualityPreset.performance)
                Text("Balanced — everyday use").tag(SharedModels.StreamQualityPreset.balanced)
                Text("Quality — sharper detail").tag(SharedModels.StreamQualityPreset.quality)
                if supportsUltra { Text("Ultra — native resolution").tag(SharedModels.StreamQualityPreset.ultra) }
            }.disabled(!isConnected)
            if let streamDescription, !streamDescription.isEmpty {
                Text(streamDescription)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if MacDistributionPolicy.allowsRemoteChanges, let textSharpnessEnabled {
                Divider()
                Toggle("Text Sharpness (HEVC 4:4:4)", isOn: textSharpnessEnabled)
                    .disabled(!supportsTextSharpness)
                Text(supportsTextSharpness
                     ? "Uses full chroma resolution for crisp code and small UI text when hardware supports it."
                     : "This host does not advertise HEVC 4:4:4 Text Sharpness.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if MacDistributionPolicy.allowsRemoteChanges,
               supportsVirtualDisplayProfiles,
               let selectedVirtualDisplayPreset {
                Divider()
                Picker("Virtual Display profile", selection: Binding(
                    get: { selectedVirtualDisplayPreset.wrappedValue ?? .laptop16x10 },
                    set: { preset in
                        selectedVirtualDisplayPreset.wrappedValue = preset
                        onApplyVirtualDisplayPreset?(preset)
                    }
                )) {
                    ForEach(VirtualDisplayProfilePreset.allCases.filter { $0 != .custom }, id: \.self) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .disabled(!isConnected)
                Text("Requests a HiDPI virtual display on the remote Mac matching the chosen aspect ratio.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(isConnected ? "Applies to this stream now. The host may adapt quality to network conditions."
                 : "Reconnect to change stream quality.")
                .font(.callout).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 440)
    }
}

/// Preserve primary controls in narrow windows. Secondary actions remain in Tools.
struct MacSessionWidthReader: ViewModifier {
    @Binding var isCompact: Bool
    func body(content: Content) -> some View {
        content.background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { isCompact = proxy.size.width < 900 }
                    .onChange(of: proxy.size.width) { isCompact = $0 < 900 }
            }
        }
    }
}

// The session uses one quiet native toolbar. Avoid layering the system glass
// capsules over custom button surfaces on macOS 26 and later.
extension ToolbarContent {
    @ToolbarContentBuilder
    func compactSessionChrome() -> some ToolbarContent {
        if #available(macOS 26, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
