import SwiftUI
import ScreenSharingRFB
import SharedModels

/// Settings read like `vamp config`: one shell prompt per group over a clear glass
/// panel, `on`/`off` pills instead of switches, and `# comments` for the fine print.
/// Same grid as Home: every label starts on the 16 pt text column.
struct ControlSettingsView: View {
    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject var appLock: AppLockService
    @ObservedObject var companion: BeetCodeRemoteSessionViewModel
    @ObservedObject var screenSharing: ScreenSharingLibraryViewModel
    @ObservedObject var unlock: StreamingUnlockStore
    @ObservedObject var usage: DailyStreamingUsage
    @State private var showsPaywall = false
    @State private var guideTopic: ControlGuideTopic?
    @State private var showsWalkthrough = false
    @State private var didResetTips = false
    @State private var copiedSSHKey = false
    @State private var copiedSSHKeyTask: Task<Void, Never>?
    @StateObject private var trusted: ClientTrustedHostsViewModel
    @AppStorage(ControlAppearance.storageKey) private var appearance = ControlAppearance.system
    @AppStorage(ControlKeyboardTheme.storageKey) private var keyboardTheme = ControlKeyboardTheme.vampStudio
    @AppStorage(ControlTrackpadSpeed.storageKey) private var trackpadSpeed = ControlTrackpadSpeed.normal
    @AppStorage("client.liveActivity.enabled") private var liveActivityEnabled = true
    @AppStorage(PictureInPicturePreferences.autoStartKey) private var autoStartPiP = true
    @AppStorage("client.clipboard.enabled") private var clipboardEnabled = true
    @AppStorage(ClientFileTransferPreference.storageKey) private var fileTransferEnabled = true
    @AppStorage(ControlExperiments.companionKey) private var companionEnabled = false

    init(environment: ClientAppEnvironment, appLock: AppLockService, companion: BeetCodeRemoteSessionViewModel,
         screenSharing: ScreenSharingLibraryViewModel, unlock: StreamingUnlockStore, usage: DailyStreamingUsage) {
        self.environment = environment
        self.appLock = appLock
        self.companion = companion
        self.screenSharing = screenSharing
        self.unlock = unlock
        self.usage = usage
        _trusted = StateObject(wrappedValue: ClientTrustedHostsViewModel(peerStore: environment.trustedPeerStore))
    }

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            ControlPage {
                header

                ControlConfigSection(command: "config look", label: "Appearance") {
                    ControlChoiceRow(key: "Theme", selection: $appearance,
                                     options: [(.system, "Auto"), (.light, "Light"), (.dark, "Dark")])
                        .accessibilityIdentifier("control.appearance")
                }

                ControlConfigSection(
                    command: "config input",
                    label: "Keyboard & Trackpad",
                    note: "Vamp Studio is the default Mac keyboard. You can also change theme or trackpad speed live from the deck’s gear menu."
                ) {
                    ControlChoiceRow(
                        key: "Keyboard",
                        selection: $keyboardTheme,
                        options: [
                            (.vampStudio, "Vamp Studio"),
                            (.liquidGlass, "Liquid Glass"),
                            (.spaceBlack, "Space Black")
                        ]
                    )
                    .accessibilityIdentifier("control.keyboard.theme")
                    ControlRule()
                    ControlChoiceRow(
                        key: "Trackpad speed",
                        selection: $trackpadSpeed,
                        options: [
                            (.slow, "Slow"),
                            (.normal, "Normal"),
                            (.fast, "Fast"),
                            (.max, "Max")
                        ]
                    )
                    .accessibilityIdentifier("control.trackpad.speed")
                }

                ControlConfigSection(command: "config stream", label: "Sync streaming",
                                     note: "Balanced is a good start on most networks.") {
                    ControlChoiceRow(key: "Quality", selection: $environment.preferredQualityPreset,
                                     options: [(.performance, "Eco"), (.balanced, "Balanced"),
                                               (.quality, "Sharp"), (.ultra, "Full")])
                    ControlRule()
                    explainedToggle(
                        "Low power",
                        detail: "Caps frame rate and resolution to save battery.",
                        isOn: $environment.lowPowerModeEnabled
                    )
                    ControlRule()
                    explainedToggle(
                        "Stats overlay",
                        detail: "Shows live FPS, latency, and bandwidth while streaming.",
                        isOn: $environment.showsStatsOverlay
                    )
                    if RemotePictureInPictureController.isSupported {
                        ControlRule()
                        explainedToggle(
                            "Auto Picture in Picture",
                            detail: appLock.isEnabled
                                ? "Paused while App Lock is on so your Mac never floats over other apps."
                                : "Floats your Mac automatically when you swipe to another app (Sync & Screen Sharing).",
                            isOn: $autoStartPiP
                        )
                        .disabled(appLock.isEnabled)
                    }
                }

                ControlConfigSection(command: "config sharing", label: "Sync controls",
                                     note: "Sharing happens only when you ask. View Only Macs never take input.") {
                    explainedToggle(
                        "View only",
                        detail: "Blocks remote clicks and typing so you can watch safely.",
                        isOn: $environment.prefersViewOnly
                    )
                    ControlRule()
                    explainedToggle(
                        "Clipboard",
                        detail: "Send and fetch text between this device and your Mac (Sync & Screen Sharing).",
                        isOn: $clipboardEnabled
                    )
                    ControlRule()
                    explainedToggle(
                        "File transfer",
                        detail: "Allow receiving and sending files with Vamp Sync.",
                        isOn: $fileTransferEnabled
                    )
                    ControlRule()
                    explainedToggle(
                        "Live Activity",
                        detail: "Shows your active Mac session on the Lock Screen and Dynamic Island.",
                        isOn: $liveActivityEnabled
                    )
                }
            } trailing: {
                ControlConfigSection(command: "config privacy", label: "Privacy and trust",
                                     note: "App Lock asks for Face ID or your passcode. iCloud syncs only your saved Mac list; passwords and pairing keys stay in Apple Keychain.") {
                    explainedToggle(
                        "App Lock",
                        detail: "Require Face ID or passcode and hide the app switcher preview.",
                        isOn: $appLock.isEnabled
                    )
                    if screenSharing.supportsICloudSync {
                        ControlRule()
                        explainedToggle(
                            "iCloud Mac Library",
                            detail: "Keeps your saved Screen Sharing Macs synced across your devices.",
                            isOn: $screenSharing.iCloudSyncEnabled
                        )
                    }
                    ControlRule()
                    NavigationLink {
                        ControlTrustedMacsView(trusted: trusted, companion: companion, screenSharing: screenSharing)
                    } label: {
                        ControlValueRow(key: "Paired Macs",
                                        value: "\(trusted.trustedHosts.count + companion.savedAssistants.count + screenSharing.savedHosts.count) →")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                    Button {
                        UIPasteboard.general.string = SSHTunnelKeyStore.authorizedKeysLine()
                        AppHaptics.selection()
                        copiedSSHKey = true
                        UIAccessibility.post(notification: .announcement, argument: String(localized: "Vamp Control SSH public key copied"))
                        copiedSSHKeyTask?.cancel()
                        copiedSSHKeyTask = Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.5))
                            guard !Task.isCancelled else { return }
                            copiedSSHKey = false
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            ControlValueRow(key: "SSH Tunnel Key", value: copiedSSHKey ? "Copied ✓" : "Copy ↗")
                            Text("Optional — paste into ~/.ssh/authorized_keys on your Mac for Screen Sharing over SSH.")
                                .font(.caption)
                                .foregroundStyle(ControlDesign.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, 8)
                        }
                    }
                    .buttonStyle(ControlRowPressStyle())
                }

                // Store builds show the Pro section; TestFlight betas too, so the
                // internal password unlock (paywall entry) can be reached there.
                if StreamingUnlockStore.isEnforced || StreamingUnlockStore.allowsSecretUnlock {
                    ControlConfigSection(command: "config pro", label: "Vamp Pro",
                                         note: "15 minutes a day are free. Vamp Pro is one payment, with no subscription.") {
                        Button { showsPaywall = true } label: {
                            ControlValueRow(key: "Vamp Pro", value: proStatus)
                        }
                        .buttonStyle(ControlRowPressStyle())
                        .accessibilityIdentifier("control.pro")
                        ControlRule()
                        Button { Task { await unlock.restore() } } label: {
                            ControlValueRow(key: "Restore Purchase", value: unlock.isLoading ? "…" : "↻")
                        }
                        .buttonStyle(ControlRowPressStyle())
                        .disabled(unlock.isLoading)
                        if let message = unlock.purchaseError ?? unlock.purchaseNotice {
                            ControlRule()
                            Text(message).font(.footnote).foregroundStyle(ControlDesign.secondary)
                                .frame(maxWidth: .infinity, minHeight: ControlDesign.lineHeight, alignment: .leading)
                        }
                    }
                }

                ControlConfigSection(command: "config experimental", label: "Experimental",
                                     note: "Early features for a future app. Off by default; Macs you already paired stay listed.") {
                    Toggle("Vamp Companion pairing", isOn: $companionEnabled)
                        .accessibilityIdentifier("control.experimental.companion")
                }

                ControlConfigSection(command: "vamp help", label: "Guide & help",
                                     note: "Learn built-in Screen Sharing setup, Vamp Sync pairing, touch gestures, Terminal Mode, and fixes for common issues.") {
                    Button {
                        AppHaptics.selection()
                        guideTopic = .setup
                    } label: {
                        ControlValueRow(key: "Setup & Screen Sharing Guide", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    .accessibilityIdentifier("control.settings.guide")
                    ControlRule()
                    Button {
                        AppHaptics.selection()
                        guideTopic = .controls
                    } label: {
                        ControlValueRow(key: "Gestures & Controls", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                    Button {
                        AppHaptics.selection()
                        guideTopic = .terminal
                    } label: {
                        ControlValueRow(key: "Terminal & AI Agents", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                    Button {
                        AppHaptics.selection()
                        guideTopic = .troubleshooting
                    } label: {
                        ControlValueRow(key: "Troubleshooting & Fixes", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                    Button {
                        AppHaptics.selection()
                        showsWalkthrough = true
                    } label: {
                        ControlValueRow(key: "Replay Welcome Walkthrough", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                    Button {
                        AppHaptics.selection()
                        ControlGuidanceKeys.resetTips()
                        didResetTips = true
                    } label: {
                        ControlValueRow(key: "Reset Tips & Checklist", value: didResetTips ? "Done ✓" : "↻")
                    }
                    .buttonStyle(ControlRowPressStyle())
                }

                ControlConfigSection(command: "open", label: "On your Mac") {
                    link("Get Vamp Sync", VampProductLinks.syncDownload)
                    ControlRule()
                    link("Help & Feedback", VampProductLinks.support)
                    ControlRule()
                    link("Privacy Policy", VampProductLinks.privacy)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Vamp Control \(version)")
                        .font(.system(.caption2, design: .monospaced).weight(.semibold)).textCase(.uppercase).tracking(1.1)
                    Text("Made for the way you Mac.").font(.footnote)
                }
                .foregroundStyle(ControlDesign.secondary)
                .padding(.leading, ControlDesign.inset)
            }
            .toggleStyle(ControlSwitchStyle())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .controlHideInlineNavigationTitle()
            .task { await trusted.refresh() }
            .onDisappear { copiedSSHKeyTask?.cancel() }
            .sheet(isPresented: $showsPaywall) {
                StreamingPaywallView(unlockStore: unlock, usage: usage, onDismiss: { showsPaywall = false })
            }
            .sheet(item: $guideTopic) { topic in
                ControlGuideView(
                    initialTopic: topic,
                    onReplayWalkthrough: {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            showsWalkthrough = true
                        }
                    }
                )
                .controlPresentationSizing(.page)
            }
            .sheet(isPresented: $showsWalkthrough) {
                ControlOnboardingView { _ in
                    UserDefaults.standard.set(true, forKey: ControlGuidanceKeys.onboardingCompleted)
                    showsWalkthrough = false
                }
                .controlPresentationSizing(.page)
            }
        }
        .tint(ControlDesign.accent)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Settings")
                .font(.system(.title, design: .serif))
                .foregroundStyle(ControlDesign.ink)
                .accessibilityAddTraits(.isHeader)
            Text("How Vamp Control looks and connects on this device.").font(.subheadline).foregroundStyle(ControlDesign.secondary)
        }
        .padding(.leading, ControlDesign.inset)
    }

    private var proStatus: String {
        if unlock.isEffectivelyUnlocked { return String(localized: "Unlocked") }
        let left = max(0, Int((DailyStreamingUsage.dailyLimitSeconds - usage.secondsUsedToday) / 60))
        return String(localized: "\(left) min left today")
    }

    private func link(_ title: LocalizedStringKey, _ url: URL) -> some View {
        Link(destination: url) { ControlValueRow(key: title, value: "↗") }
            .buttonStyle(ControlRowPressStyle())
    }

    private func explainedToggle(
        _ title: LocalizedStringKey,
        detail: LocalizedStringKey,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(ControlDesign.ink)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 6)
        }
    }
}

/// A scrolling Control page on the ambient backdrop, laid out on the shared grid.
/// One scrolling column of sections on compact screens. On an open Duo held like a book
/// OR a regular-height wide iPad, `trailing` becomes a second column; everywhere else it follows `content`.
struct ControlPage<Content: View, Trailing: View>: View {
    private let content: Content
    private let trailing: Trailing
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var fold: ControlFold?
    @State private var layoutWidth: CGFloat = 0

    init(@ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.content = content()
        self.trailing = trailing()
    }

    private var showsTwoColumns: Bool {
        guard Trailing.self != EmptyView.self else { return false }
        if let fold, fold.isVertical { return true }
        return layoutWidth >= ControlDesign.wideMinWidth && verticalSizeClass == .regular
    }

    var body: some View {
        ScrollView {
            Group {
                if showsTwoColumns {
                    let spacing = fold.map(\.bandThickness) ?? ControlDesign.section
                    HStack(alignment: .top, spacing: spacing) {
                        if let fold, fold.isVertical {
                            column { content }.frame(width: max(fold.primaryEnd, 240), alignment: .leading)
                        } else {
                            column { content }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        column { trailing }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: ControlDesign.wideMaxWidth, alignment: .leading)
                } else {
                    column { content; trailing }.frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
                }
            }
            .background { ControlHingeReader(fold: $fold) }
            .padding(.horizontal, ControlDesign.gutter)
            .padding(.top, ControlDesign.gap)
            .padding(.bottom, ControlDesign.section)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { layoutWidth = $0 }
        .controlAnimation(.smooth, value: fold)
        .controlAnimation(.smooth, value: showsTwoColumns)
        .background { ControlBackground() }
    }

    private func column<C: View>(@ViewBuilder _ sections: () -> C) -> some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) { sections() }
    }
}

extension ControlPage where Trailing == EmptyView {
    init(@ViewBuilder content: () -> Content) {
        self.init(content: content, trailing: { EmptyView() })
    }
}

/// `$ command` over one glass panel of lines, with an optional `# note` beneath.
struct ControlConfigSection<Content: View>: View {
    let command: String
    let label: LocalizedStringKey
    var note: LocalizedStringKey?
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlPrompt(command: command, label: label)
            VStack(spacing: 0) { content }
                .font(.body)
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()
            if let note {
                Text(note).font(.footnote).foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ControlDesign.inset)
            }
        }
    }
}

/// `key ··· value`, one line. Used for navigation and links.
struct ControlValueRow: View {
    let key: LocalizedStringKey
    let value: String
    var body: some View {
        HStack(spacing: ControlDesign.stack) {
            Text(key).foregroundStyle(ControlDesign.ink)
            Spacer(minLength: ControlDesign.gap)
            Text(verbatim: value).foregroundStyle(ControlDesign.secondary)
        }
        .font(.body)
        .frame(minHeight: ControlDesign.lineHeight)
        .contentShape(Rectangle())
    }
}

/// A switch as a terminal flag: `● on` / `○ off`. Fixed width, so nothing shifts.
struct ControlToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let tint = configuration.isOn ? ControlDesign.available : ControlDesign.secondary
        Button {
            AppHaptics.selection()
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: ControlDesign.stack) {
                configuration.label.foregroundStyle(ControlDesign.ink)
                Spacer(minLength: ControlDesign.gap)
                HStack(spacing: 6) {
                    Circle().fill(configuration.isOn ? tint : .clear)
                        .overlay { Circle().strokeBorder(tint, lineWidth: 1.2) }
                        .frame(width: 8, height: 8)
                    Text(configuration.isOn ? "on" : "off")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 72, height: ControlDesign.smallButtonHeight)
                .background(tint.opacity(configuration.isOn ? 0.14 : 0.08), in: Capsule())
                .controlAnimation(.snappy(duration: 0.18), value: configuration.isOn)
            }
            .frame(minHeight: ControlDesign.lineHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// `key` above a row of capsules, the chosen one filled: a segmented control in mono.
/// Automatically stacks cleanly on narrow 320–375 pt viewports or Accessibility Dynamic Type sizes.
struct ControlChoiceRow<Value: Hashable>: View {
    let key: LocalizedStringKey
    @Binding var selection: Value
    let options: [(Value, LocalizedStringKey)]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var rowWidth: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            Text(key).foregroundStyle(ControlDesign.secondary)
            if dynamicTypeSize.isAccessibilitySize {
                verticalOptions
            } else if rowWidth < 300 || dynamicTypeSize >= .xxxLarge {
                wrappedGridOptions
            } else {
                horizontalTrack
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
        .padding(.vertical, ControlDesign.stack)
    }

    private var horizontalTrack: some View {
        HStack(spacing: 4) {
            ForEach(options.indices, id: \.self) { index in
                let (value, title) = options[index]
                let isOn = selection == value
                Button {
                    AppHaptics.selection()
                    selection = value
                } label: {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .padding(.horizontal, 6)
                        .foregroundStyle(isOn ? ControlDesign.buttonInk : ControlDesign.ink)
                        .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                        .background(isOn ? ControlDesign.accent : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(4)
        .background(ControlDesign.ink.opacity(0.06), in: Capsule())
        .controlAnimation(.snappy(duration: 0.2), value: selection)
    }

    private var wrappedGridOptions: some View {
        let columns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
        return LazyVGrid(columns: columns, spacing: 6) {
            ForEach(options.indices, id: \.self) { index in
                let (value, title) = options[index]
                let isOn = selection == value
                Button {
                    AppHaptics.selection()
                    selection = value
                } label: {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(isOn ? ControlDesign.buttonInk : ControlDesign.ink)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget)
                        .background(isOn ? ControlDesign.accent : ControlDesign.ink.opacity(0.06), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .controlAnimation(.snappy(duration: 0.2), value: selection)
    }

    private var verticalOptions: some View {
        VStack(spacing: 6) {
            ForEach(options.indices, id: \.self) { index in
                let (value, title) = options[index]
                let isOn = selection == value
                Button {
                    AppHaptics.selection()
                    selection = value
                } label: {
                    HStack {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: ControlDesign.gap)
                        if isOn {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.bold))
                        }
                    }
                    .foregroundStyle(isOn ? ControlDesign.buttonInk : ControlDesign.ink)
                    .padding(.horizontal, ControlDesign.stack)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: ControlDesign.minTouchTarget, alignment: .leading)
                    .background(
                        isOn ? ControlDesign.accent : ControlDesign.ink.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .controlAnimation(.snappy(duration: 0.2), value: selection)
    }
}

/// Every Mac this device trusts, with its fingerprint and a way to undo it.
struct ControlTrustedMacsView: View {
    @ObservedObject var trusted: ClientTrustedHostsViewModel
    @ObservedObject var companion: BeetCodeRemoteSessionViewModel
    @ObservedObject var screenSharing: ScreenSharingLibraryViewModel
    /// This device's fingerprint, shown beside the list in the Trusted tab.
    var deviceFingerprint: String?
    @State private var forgetAction: (() -> Void)?
    @State private var forgetDialogTitle: LocalizedStringKey = "Remove this Mac’s pairing?"
    @State private var forgetDialogMessage: LocalizedStringKey = "You’ll need to pair again before reconnecting."
    @State private var forgetConfirmLabel: LocalizedStringKey = "Remove pairing"
    @State private var showsForget = false
    @State private var showsPairingGuide = false
    @State private var editingScreenSharingHost: SavedScreenSharingHost?
    @State private var pinnedSSHHosts: [(hostPort: String, fingerprint: String)] = []

    var body: some View {
        ControlPage {
            if trusted.trustedHosts.isEmpty && companion.savedAssistants.isEmpty && screenSharing.savedHosts.isEmpty {
                VStack(alignment: .leading, spacing: ControlDesign.gap) {
                    ControlPrompt(command: "ls paired", label: "Paired & Saved Macs")
                    VStack(alignment: .leading, spacing: ControlDesign.stack) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No saved or paired Macs yet")
                                .font(.headline)
                                .foregroundStyle(ControlDesign.ink)
                            Text("Connect via built-in macOS Screen Sharing (passwords stay in Apple Keychain on this device) or pair with Vamp Sync by comparing fingerprints once. Saved and trusted Macs appear here so you can edit or remove them anytime.")
                                .font(.subheadline)
                                .foregroundStyle(ControlDesign.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button {
                            AppHaptics.selection()
                            showsPairingGuide = true
                        } label: {
                            ControlCapsule(title: "Setup & pairing guide", symbol: "book")
                        }
                        .buttonStyle(ControlPressStyle())
                    }
                    .padding(ControlDesign.inset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .controlGlass()
                }
            }
            if !trusted.trustedHosts.isEmpty {
                ControlConfigSection(command: "ls paired --sync", label: "Vamp Sync",
                                     note: "Revoke a Mac and it asks for approval again.") {
                    ForEach(Array(trusted.trustedHosts.enumerated()), id: \.element.id) { index, host in
                        if index > 0 { ControlRule() }
                        pairedRow(name: host.displayName,
                                  detail: ControlConnectionProgress.grouped(host.fingerprint),
                                  action: "Revoke") {
                            forgetDialogTitle = "Revoke this Mac’s pairing?"
                            forgetDialogMessage = "Vamp Sync will ask for approval again next time you connect."
                            forgetConfirmLabel = "Revoke pairing"
                            forgetAction = { Task { await trusted.forget(host) } }
                            showsForget = true
                        }
                    }
                }
            }
            if !screenSharing.savedHosts.isEmpty {
                ControlConfigSection(command: "ls saved --screensharing", label: "Mac Screen Sharing",
                                     note: "Edit credentials/SSH settings anytime. Forgetting a Mac removes its address, SSH host pin, and Keychain password from this device.") {
                    ForEach(Array(screenSharing.savedHosts.enumerated()), id: \.element.id) { index, host in
                        if index > 0 { ControlRule() }
                        let info = VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: host.displayName).font(.body.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                            Text(verbatim: "\(host.hostname):\(host.port)\(host.username.isEmpty ? "" : " · \(host.username)")\(host.usesSSHTunnel ? " · SSH" : "")")
                                .font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        let rowActions = HStack(spacing: 6) {
                            Button {
                                AppHaptics.selection()
                                editingScreenSharingHost = host
                            } label: {
                                ControlCapsule(title: "Edit")
                            }
                            .buttonStyle(ControlPressStyle())

                            Button {
                                forgetDialogTitle = "Forget \(host.displayName)?"
                                forgetDialogMessage = "This removes the saved Mac, its SSH host-key pin, and any password stored in Apple Keychain."
                                forgetConfirmLabel = "Forget Mac"
                                forgetAction = {
                                    screenSharing.forgetHost(host.id)
                                    pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
                                }
                                showsForget = true
                            } label: {
                                ControlCapsule(title: "Forget", style: .end)
                            }
                            .buttonStyle(ControlPressStyle())
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: ControlDesign.gap) {
                                info.frame(minWidth: 160, alignment: .leading)
                                Spacer(minLength: ControlDesign.gap)
                                rowActions
                            }
                            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                                info
                                rowActions
                            }
                        }
                        .padding(.vertical, ControlDesign.stack)
                    }
                }
            }
            if !pinnedSSHHosts.isEmpty {
                ControlConfigSection(command: "ssh-keygen -l", label: "Pinned SSH Host Keys",
                                     note: "Vamp Control remembers each SSH server’s host key on first connect. Reset a pin only if you reinstalled macOS or changed that Mac’s IP.") {
                    ForEach(Array(pinnedSSHHosts.enumerated()), id: \.element.hostPort) { index, entry in
                        if index > 0 { ControlRule() }
                        pairedRow(name: entry.hostPort, detail: entry.fingerprint, action: "Reset") {
                            forgetDialogTitle = "Reset SSH host key for \(entry.hostPort)?"
                            forgetDialogMessage = "Vamp Control will trust the Mac’s new SSH host key the next time you connect. Only reset if you reinstalled macOS or reassigned this IP."
                            forgetConfirmLabel = "Reset Host Key"
                            forgetAction = {
                                if let colon = entry.hostPort.lastIndex(of: ":"),
                                   let port = UInt16(entry.hostPort[entry.hostPort.index(after: colon)...]) {
                                    let host = String(entry.hostPort[..<colon])
                                    SSHTunnelKeyStore.clearPinnedFingerprint(host: host, port: port)
                                }
                                pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
                            }
                            showsForget = true
                        }
                    }
                }
            }
            if !companion.savedAssistants.isEmpty {
                ControlConfigSection(command: "ls paired --companion", label: "Vamp Companion") {
                    ForEach(Array(companion.savedAssistants.enumerated()), id: \.element.id) { index, saved in
                        if index > 0 { ControlRule() }
                        pairedRow(name: saved.displayName, detail: saved.address, action: "Forget") {
                            forgetDialogTitle = "Forget \(saved.displayName)?"
                            forgetDialogMessage = "You’ll need its pairing code to connect again."
                            forgetConfirmLabel = "Forget Mac"
                            forgetAction = { companion.forget(saved) }
                            showsForget = true
                        }
                    }
                }
            }
            if let error = trusted.errorMessage {
                ControlNotice(message: error)
            }
        } trailing: {
            if let deviceFingerprint {
                ControlConfigSection(command: "whoami", label: "This device",
                                     note: "A Mac shows this fingerprint when it asks to approve this device. Approve only when they match.") {
                    Text(verbatim: ControlConnectionProgress.grouped(deviceFingerprint))
                        .font(.system(.subheadline, design: .monospaced)).foregroundStyle(ControlDesign.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, ControlDesign.stack)
                }
            }
        }
        .navigationTitle("Paired Macs")
        .task {
            pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
            await trusted.refresh()
        }
        .confirmationDialog(forgetDialogTitle, isPresented: $showsForget, titleVisibility: .visible) {
            Button(forgetConfirmLabel, role: .destructive) { forgetAction?(); forgetAction = nil }
            Button("Cancel", role: .cancel) { forgetAction = nil }
        } message: { Text(forgetDialogMessage) }
        .sheet(isPresented: $showsPairingGuide) {
            ControlGuideView(initialTopic: .setup)
                .controlPresentationSizing(.page)
        }
        .sheet(item: $editingScreenSharingHost) { host in
            ScreenSharingCredentialsSheet(
                host: host,
                initialPassword: screenSharing.savedPassword(for: host.id) ?? "",
                allowsEditingEndpoint: true,
                onSaveOnly: { updatedHost, password in
                    _ = screenSharing.saveHost(updatedHost, password: password)
                    pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
                    editingScreenSharingHost = nil
                }
            ) { updatedHost, password in
                _ = screenSharing.saveHost(updatedHost, password: password)
                pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
                editingScreenSharingHost = nil
            }
            .controlPresentationSizing(.form)
        }
    }

    private func pairedRow(name: String, detail: String, action: LocalizedStringKey,
                           perform: @escaping () -> Void) -> some View {
        let info = VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: name).font(.body.weight(.semibold)).foregroundStyle(ControlDesign.ink)
            Text(verbatim: detail).font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        let actionButton = Button(action: perform) {
            ControlCapsule(title: action, style: .end)
        }
        .buttonStyle(ControlPressStyle())

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: ControlDesign.stack) {
                info.frame(minWidth: 200, alignment: .leading)
                Spacer(minLength: ControlDesign.gap)
                actionButton
            }
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                info
                actionButton
            }
        }
        .padding(.vertical, ControlDesign.stack)
    }
}

/// A native switch on a full-height settings row, green when on.
struct ControlSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(ControlDesign.available)
            .foregroundStyle(ControlDesign.ink)
            .frame(minHeight: ControlDesign.lineHeight)
    }
}

/// Paired Macs on their own, for the Trusted tab.
struct ControlTrustedTab: View {
    let environment: ClientAppEnvironment
    @ObservedObject var companion: BeetCodeRemoteSessionViewModel
    @ObservedObject var screenSharing: ScreenSharingLibraryViewModel
    @StateObject private var trusted: ClientTrustedHostsViewModel

    init(environment: ClientAppEnvironment, companion: BeetCodeRemoteSessionViewModel,
         screenSharing: ScreenSharingLibraryViewModel) {
        self.environment = environment
        self.companion = companion
        self.screenSharing = screenSharing
        _trusted = StateObject(wrappedValue: ClientTrustedHostsViewModel(peerStore: environment.trustedPeerStore))
    }

    var body: some View {
        NavigationStack {
            ControlTrustedMacsView(trusted: trusted, companion: companion, screenSharing: screenSharing,
                                   deviceFingerprint: environment.clientIdentity.publicKeyFingerprint)
                .navigationBarTitleDisplayMode(.inline)
        }
        .tint(ControlDesign.accent)
    }
}
