import SwiftUI
import SharedModels
import SharedProtocol
import SharedUtilities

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
    /// Where the action sits in the session menu. Order here is order on screen.
    enum Section: CaseIterable {
        case picture, clipboard, remoteMac, share

        var title: String {
            switch self {
            case .picture: "Picture"
            case .clipboard: "Clipboard"
            case .remoteMac: "Remote Mac"
            case .share: "Share"
            }
        }
    }

    let id: String
    let title: String
    let symbol: String
    var section: Section = .picture
    /// One word. Set only on the everyday actions: they become the row of icons on top of the menu.
    var shortTitle: String? = nil
    var enabled = true
    var shortcut: KeyEquivalent? = nil
    let perform: () -> Void
}

// MARK: - Session bar

/// The one bar for every session, whichever transport carries it (Vamp Sync, Screen
/// Sharing, Vamp Assistant): the Mac you are on, how you see it, what you can do, End.
/// Every control is a stock toolbar control, so macOS draws its own glass around them.
struct MacSessionBar<Source: View>: ToolbarContent {
    let hostName: String
    var tone: MacStatusTone = .live
    /// Says what the dot says when something needs attention; otherwise the live numbers, or nothing.
    let status: String
    let details: MacConnectionDetails

    let sourceTitle: String
    let sourceSymbol: String
    var sourceDisabled = false

    @Binding var displayModeRaw: String
    @Binding var viewOnly: Bool
    @Binding var showsStats: Bool
    @Binding var quickActionID: String

    let actions: [MacSessionAction]
    let canSendInput: Bool
    var sendKey: ((MacRemoteShortcut) -> Void)?
    var showKeyboardHelp: (() -> Void)?
    let isCompact: Bool
    let onEnd: () -> Void
    @ViewBuilder let source: Source

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            MacSessionHostButton(hostName: hostName, tone: tone, status: status, details: details, isCompact: isCompact)
        }
        ToolbarItemGroup(placement: .principal) {
            Menu { source.macMenuIcons() } label: {
                Label(sourceTitle, systemImage: sourceSymbol).labelStyle(.titleAndIcon)
            }
            .disabled(sourceDisabled)
            .help("Choose a display or an app window")
            MacDisplaySizingPicker(selection: $displayModeRaw)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            MacViewOnlyToggle(viewOnly: $viewOnly)
            if !isCompact, let quick = actions.first(where: { $0.id == quickActionID }) {
                Button(action: quick.perform) { Label(quick.title, systemImage: quick.symbol) }
                    .disabled(!quick.enabled)
                    .help(quick.title)
            }
            MacSessionToolsMenu(actions: actions, canSendInput: canSendInput, sendKey: sendKey,
                                showKeyboardHelp: showKeyboardHelp, showsStats: $showsStats,
                                quickActionID: $quickActionID)
        }
        if #available(macOS 26.0, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItem(placement: .primaryAction) { MacEndSessionButton(action: onEnd) }
    }
}

/// The remote Mac as a contact: its own shape, a presence dot and its name, on one line.
/// A healthy connection says nothing more unless live stats are on. Click for the details.
private struct MacSessionHostButton: View {
    let hostName: String
    let tone: MacStatusTone
    let status: String
    let details: MacConnectionDetails
    let isCompact: Bool
    @State private var showsDetails = false
    /// Every other control fades when the window loses key; so does the dot.
    @Environment(\.controlActiveState) private var controlActiveState

    /// In a narrow window a long name wins over the numbers: the name is never cut for them.
    private var showsStatus: Bool {
        !status.isEmpty && (tone != .live || !isCompact || hostName.count <= 20)
    }

    var body: some View {
        Button { showsDetails.toggle() } label: {
            HStack(spacing: 8) {
                device
                Text(hostName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 260, alignment: .leading)
                if showsStatus {
                    ZStack(alignment: .leading) {
                        // Holds the width of two-digit numbers, so 8 → 12 ms never moves the bar.
                        if tone == .live { Text("60 fps · 88 ms").hidden() }
                        Text(status)
                    }
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
            .fixedSize()
            .padding(.leading, 6)
            .padding(.trailing, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(hostName): connection details")
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Connection status")
        .accessibilityValue("\(hostName), \(status.isEmpty ? "Connected" : status)")
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) { details }
    }

    /// The dot sits in a real cut-out, so it needs no outline on any background.
    private var device: some View {
        Image(systemName: MacBrand.deviceSymbol(for: hostName))
            .font(.system(size: 15, weight: .medium))
            .frame(width: 24, height: 20)
            .overlay(alignment: .bottomTrailing) {
                Circle().frame(width: 11, height: 11).offset(x: 2, y: 1)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(controlActiveState == .inactive ? MacBrand.idle : tone.color)
                    .frame(width: 7, height: 7)
                    .offset(x: 0, y: -1)
            }
    }
}

/// Fit, Fill, 1:1. All three are always visible, so the current one never has to be read.
private struct MacDisplaySizingPicker: View {
    @Binding var selection: String

    var body: some View {
        Picker("Display Size", selection: $selection) {
            Image(systemName: "rectangle.inset.filled")
                .accessibilityLabel("Fit Display")
                .help("Fit: show the whole remote screen")
                .tag(DisplayMappingEngine.DisplayMode.fitDisplay.rawValue)
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .accessibilityLabel("Fill Window")
                .help("Fill: edges may be cropped")
                .tag(DisplayMappingEngine.DisplayMode.fillScreen.rawValue)
            Image(systemName: "1.magnifyingglass")
                .accessibilityLabel("Actual Size")
                .help("Actual Size: one remote pixel per pixel")
                .tag(DisplayMappingEngine.DisplayMode.actualSize.rawValue)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

/// An eye that lights up while you only watch.
private struct MacViewOnlyToggle: View {
    @Binding var viewOnly: Bool

    /// The App Store edition never sends input, whatever the preference says.
    private var editionAllowsControl: Bool { MacDistributionPolicy.allowsRemoteChanges }

    var body: some View {
        Toggle(isOn: editionAllowsControl ? $viewOnly : .constant(true)) {
            Label("View Only", systemImage: "eye")
        }
        .toggleStyle(.button)
        .disabled(!editionAllowsControl)
        .help(!editionAllowsControl ? "This edition of Vamp Control is view only"
              : (viewOnly ? "View only. Click to use your mouse and keyboard" : "Switch to view only"))
    }
}

private struct MacEndSessionButton: View {
    let action: () -> Void

    var body: some View {
        if #available(macOS 26.0, *) {
            button.buttonStyle(.glassProminent).tint(MacBrand.crimson)
        } else {
            button.buttonStyle(.borderedProminent).tint(MacBrand.crimson)
        }
    }

    private var button: some View {
        Button("End", action: action)
            .help("End this session (⇧⌘D)")
            .accessibilityLabel("End session")
    }
}

/// Both transports supply only the actions they implement. The everyday ones are a row of
/// icons on top, as in an iPhone menu; the rest sit under named sections.
struct MacSessionToolsMenu: View {
    let actions: [MacSessionAction]
    let canSendInput: Bool
    var sendKey: ((MacRemoteShortcut) -> Void)?
    var showKeyboardHelp: (() -> Void)?
    @Binding var showsStats: Bool
    @Binding var quickActionID: String

    var body: some View {
        Menu {
            Group {
                everydayRow
                sections
            }
            .macMenuIcons()
        } label: {
            Label("Tools", systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help("Session tools")
    }

    @ViewBuilder
    private var everydayRow: some View {
        let group = ControlGroup {
            ForEach(actions.filter { $0.shortTitle != nil }) { action in
                Button(action: action.perform) {
                    Label(action.shortTitle ?? action.title, systemImage: action.symbol)
                }
                .disabled(!action.enabled)
                .help(action.title)
            }
        }
        if #available(macOS 14.0, *) { group.controlGroupStyle(.palette) } else { group }
    }

    @ViewBuilder
    private var sections: some View {
        ForEach(MacSessionAction.Section.allCases, id: \.self) { section in
            let items = actions.filter { $0.section == section && $0.shortTitle == nil }
            if !items.isEmpty || (section == .remoteMac && sendKey != nil) {
                Section(section.title) {
                    ForEach(items, content: row)
                    if section == .remoteMac, let sendKey { sendKeyMenu(sendKey) }
                }
            }
        }
        Section("This Window") {
            Toggle(isOn: $showsStats) { Label("Show Live Stats", systemImage: "waveform.path.ecg") }
            Picker(selection: Binding(
                get: { actions.contains(where: { $0.id == quickActionID }) ? quickActionID : "none" },
                set: { quickActionID = $0 })) {
                Text("None").tag("none")
                Divider()
                ForEach(actions) { Label($0.title, systemImage: $0.symbol).tag($0.id) }
            } label: {
                Label("Pin to Toolbar", systemImage: "pin")
            }
            if let showKeyboardHelp {
                Button(action: showKeyboardHelp) { Label("Keyboard Shortcuts…", systemImage: "keyboard") }
            }
        }
    }

    private func row(_ action: MacSessionAction) -> some View {
        Button(action: action.perform) { Label(action.title, systemImage: action.symbol) }
            .disabled(!action.enabled)
            .keyboardShortcut(action.shortcut.map { KeyboardShortcut($0, modifiers: [.control, .option]) })
    }

    private func sendKeyMenu(_ sendKey: @escaping (MacRemoteShortcut) -> Void) -> some View {
        Menu {
            ForEach(MacRemoteShortcut.allCases) { key in
                Button(key.title) { sendKey(key) }
                    .disabled(!canSendInput)
            }
        } label: {
            Label("Send Key", systemImage: "command")
        }
    }
}

/// The connection, as the grouped rows used in Settings.
struct MacConnectionDetails: View {
    let hostName: String
    let transportConnected: Bool
    let receivingVideo: Bool
    /// The measured numbers, when the transport has any.
    var readout = ""
    let readiness: MacInputReadiness
    let keyboardFocused: Bool
    let unavailable: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: MacBrand.deviceSymbol(for: hostName))
                    .font(.system(size: 26))
                    .frame(width: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(hostName)
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    MacStatusPill(title: transportConnected ? "Connected" : "Reconnecting",
                                  tone: transportConnected ? .live : .attention)
                }
            }
            VStack(spacing: 0) {
                row("Picture", receivingVideo ? (readout.isEmpty ? "Live" : readout) : "Waiting", symbol: "display")
                MacSettingsDivider()
                row("Pointer", readiness.canSendInput ? "Ready" : readiness.message, symbol: "cursorarrow")
                MacSettingsDivider()
                row("Keyboard types on", keyboardFocused ? "Remote Mac" : "This Mac", symbol: "keyboard")
            }
            .macCard(radius: 14)
            if !unavailable.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    MacMetaLabel(text: "Not on this connection")
                    Text(unavailable.joined(separator: ", "))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
    }

    private func row(_ title: String, _ value: String, symbol: String) -> some View {
        MacSettingsRow(title: title, systemImage: symbol) {
            Text(value)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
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
            Text("⌘Q Quit · ⌘M Minimize · ⌘H Hide · ⌘, Settings\n⌘N New Window · ⇧⌘D End Session\n⌃⌥S Screenshot · ⌃⌥T Terminal · ⌃⌥A Choose App · ⌃⌥⇥ Send ⌘Tab\n⌃⌥[ / ⌃⌥] Switch remote display\n⌘R Refresh Macs (outside a session)")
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
            Text("macOS reserves some shortcuts before Vamp receives them. Use ••• → Send Key for Command-Tab, Command-Space and Control-arrows.")
                .foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24)
        .frame(width: 500)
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
                        guard preset != .custom else { return }
                        selectedVirtualDisplayPreset.wrappedValue = preset
                        onApplyVirtualDisplayPreset?(preset)
                    }
                )) {
                    if selectedVirtualDisplayPreset.wrappedValue == .custom {
                        Text(VirtualDisplayProfilePreset.custom.displayName).tag(VirtualDisplayProfilePreset.custom)
                    }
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
