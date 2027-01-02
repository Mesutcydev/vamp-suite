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
    @AppStorage(ControlAppearance.storageKey) private var appearance = ControlAppearance.default
    @AppStorage(ControlKeyboardTheme.storageKey) private var keyboardTheme = ControlKeyboardTheme.vampStudio
    @AppStorage(ControlTrackpadSpeed.storageKey) private var trackpadSpeed = ControlTrackpadSpeed.normal
    @AppStorage(LiveActivityPreferences.enabledKey) private var liveActivityEnabled = false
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

    private var appearanceNote: LocalizedStringKey? {
        guard appearance.active == .night else { return nil }
        return UIDevice.current.userInterfaceIdiom == .pad
            ? "Night uses the moonlit room backdrop and dark glass."
            : "Night puts your Macs on a moonlit desk."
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

                ControlConfigSection(command: "config look", label: "Appearance",
                                     note: appearanceNote) {
                    ControlChoiceRow(key: "Theme", selection: Binding { appearance.active } set: { appearance = $0 },
                                     options: [(.night, "Night"), (.system, "Auto"), (.light, "Light"), (.dark, "Dark")])
                        .accessibilityIdentifier("control.appearance")
                }

                ControlConfigSection(
                    command: "config input",
                    label: "Keyboard & Trackpad",
                    note: appearance.active == .paper
                        ? "Paper draws the keyboard and trackpad too. You can also change trackpad speed live from the deck’s gear menu."
                        : "Vamp Studio is the default Mac keyboard. You can also change theme or trackpad speed live from the deck’s gear menu."
                ) {
                    if appearance.active != .paper {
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
                    }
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
                        "Live Activity & Dynamic Island",
                        detail: "Shows your active Mac session on the Lock Screen and Dynamic Island.",
                        isOn: $liveActivityEnabled
                    )
                    .accessibilityIdentifier("control.liveActivity")
                    .onChange(of: liveActivityEnabled) { _, _ in
                        environment.sessionCoordinator.syncLiveActivityPreference()
                    }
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
                        ControlTrustedMacsView(trusted: trusted, companion: companion, screenSharing: screenSharing,
                                               deviceFingerprint: environment.clientIdentity.publicKeyFingerprint)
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
                    let proNote: LocalizedStringKey = StreamingUnlockStore.isEnforced
                        ? "15 minutes a day are free. Vamp Pro is one payment, with no subscription."
                        : "TestFlight beta — streaming is unlimited with no daily cap."
                    ControlConfigSection(command: "config pro", label: "Vamp Pro", note: proNote) {
                        Button { showsPaywall = true } label: {
                            ControlValueRow(key: "Vamp Pro", value: proStatus)
                        }
                        .buttonStyle(ControlRowPressStyle())
                        .accessibilityIdentifier("control.pro")
                        if StreamingUnlockStore.isEnforced {
                            ControlRule()
                            Button { Task { await unlock.restore() } } label: {
                                ControlValueRow(key: "Restore Purchase", value: unlock.isLoading ? "…" : "↻")
                            }
                            .buttonStyle(ControlRowPressStyle())
                            .disabled(unlock.isLoading)
                        }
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
                    NavigationLink {
                        ControlDiagnosticsView(environment: environment)
                    } label: {
                        ControlValueRow(key: "Connection Diagnostics", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    .accessibilityIdentifier("control.settings.diagnostics")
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
        if !StreamingUnlockStore.isEnforced {
            return unlock.isEffectivelyUnlocked ? String(localized: "Beta — Unlocked") : String(localized: "Beta — Unlimited")
        }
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
            .padding(.horizontal, ControlDesign.gutter)
            .padding(.top, ControlDesign.gap)
            .padding(.bottom, ControlDesign.section)
            .frame(maxWidth: .infinity)
        }
        .background { ControlHingeReader(fold: $fold) }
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
    @Environment(\.isPaper) private var isPaper
    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlPrompt(command: command, label: label)
            let lines = VStack(spacing: 0) { content }
                .font(.body)
                .padding(.horizontal, ControlDesign.inset)
            if isPaper {
                // On paper a list sits between two rules instead of in a box.
                lines
                    .overlay(alignment: .top) { Rectangle().fill(ControlPaper.ink).frame(height: 1) }
                    .overlay(alignment: .bottom) { Rectangle().fill(ControlPaper.ink).frame(height: 1) }
            } else {
                lines.controlGlass()
            }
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

/// `key` above a row of capsules, the chosen one filled: a segmented control in mono.
/// Automatically stacks cleanly on narrow 320–375 pt viewports or Accessibility Dynamic Type sizes.
struct ControlChoiceRow<Value: Hashable>: View {
    let key: LocalizedStringKey
    @Binding var selection: Value
    let options: [(Value, LocalizedStringKey)]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isPaper) private var isPaper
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
        .background(isPaper ? .white : ControlDesign.ink.opacity(0.06), in: Capsule())
        .overlay { if isPaper { Capsule().strokeBorder(ControlPaper.ink, lineWidth: 1).allowsHitTesting(false) } }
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
                        .background(isOn ? ControlDesign.accent : (isPaper ? .white : ControlDesign.ink.opacity(0.06)), in: Capsule())
                        .overlay { if isPaper { Capsule().strokeBorder(ControlPaper.ink, lineWidth: 1).allowsHitTesting(false) } }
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
                        isOn ? ControlDesign.accent : (isPaper ? .white : ControlDesign.ink.opacity(0.06)),
                        in: RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                    )
                    .overlay {
                        if isPaper {
                            RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                                .strokeBorder(ControlPaper.ink, lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .controlAnimation(.snappy(duration: 0.2), value: selection)
    }
}

/// Every Mac this device trusts, drawn as it is: this device on top and a line down to each Mac.
/// A solid line is a pairing by key, a dashed one is only a saved password. Tap a Mac for its code
/// and the way to undo it.
struct ControlTrustedMacsView: View {
    @ObservedObject var trusted: ClientTrustedHostsViewModel
    @ObservedObject var companion: BeetCodeRemoteSessionViewModel
    @ObservedObject var screenSharing: ScreenSharingLibraryViewModel
    /// This device's fingerprint, one tap away under the drawing of the device.
    let deviceFingerprint: String
    @ObservedObject private var thumbnails = ControlHostThumbnails.shared
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var openEntry: String?
    @State private var forgetAction: (() -> Void)?
    @State private var forgetDialogTitle: LocalizedStringKey = "Remove this Mac’s pairing?"
    @State private var forgetDialogMessage: LocalizedStringKey = "You’ll need to pair again before reconnecting."
    @State private var forgetConfirmLabel: LocalizedStringKey = "Remove pairing"
    @State private var showsForget = false
    @State private var showsPairingGuide = false
    @State private var editingScreenSharingHost: SavedScreenSharingHost?
    @State private var pinnedSSHHosts: [(hostPort: String, fingerprint: String)] = []

    private static let deviceEntry = "device"

    /// One line on the page: a Mac, or an SSH server this device remembers.
    private struct Entry: Identifiable {
        let id: String
        let name: String
        let meta: String
        var hostID: UUID?
        /// False when only a password is saved, so the line to it is dashed.
        var isKeyed = true
        /// Shown when open: a grouped fingerprint or an address.
        let detail: String
        let copyValue: String
        var edit: (() -> Void)?
        let removeLabel: LocalizedStringKey
        let remove: () -> Void
    }

    var body: some View {
        let macs = macEntries
        ControlPage {
            VStack(alignment: .leading, spacing: 0) {
                deviceRow(hasMacs: !macs.isEmpty)
                if macs.isEmpty {
                    emptyRow
                } else {
                    ForEach(Array(macs.enumerated()), id: \.element.id) { index, entry in
                        macRow(entry, isLast: index == macs.count - 1)
                    }
                    Text(legend(for: macs)).font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, showsDrawings ? ControlTrustLine.trunkWidth : 0)
                        .padding(.top, ControlDesign.stack)
                }
            }
            if !pinnedSSHHosts.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ControlPrompt(command: "ssh-keygen -l", label: "Pinned SSH Host Keys")
                        .padding(.leading, -ControlDesign.inset)
                    ForEach(sshEntries) { entry in
                        VStack(alignment: .leading, spacing: 0) {
                            rowButton(entry) { rowText(entry) }
                            if openEntry == entry.id { drawer(entry) }
                        }
                        .padding(.vertical, ControlDesign.gap)
                    }
                }
            }
            if let error = trusted.errorMessage {
                ControlNotice(message: error)
            }
        }
        .controlAnimation(.snappy(duration: 0.28), value: openEntry)
        .navigationTitle("Paired Macs")
        .task {
            pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
            await trusted.refresh()
        }
        .sheet(isPresented: $showsPairingGuide) {
            ControlGuideView(initialTopic: .setup)
                .controlPresentationSizing(.page)
        }
        .confirmationDialog(forgetDialogTitle, isPresented: $showsForget, titleVisibility: .visible) {
            Button(forgetConfirmLabel, role: .destructive) { forgetAction?(); forgetAction = nil }
            Button("Cancel", role: .cancel) { forgetAction = nil }
        } message: { Text(forgetDialogMessage) }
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

    // MARK: Entries

    private var macEntries: [Entry] {
        let sync = trusted.trustedHosts.map { host in
            Entry(id: "sync-\(host.id)", name: host.displayName,
                  meta: Self.meta("Vamp Sync", lastUsed: host.lastSeenAt ?? host.trustedAt), hostID: host.id,
                  detail: ControlConnectionProgress.grouped(host.fingerprint), copyValue: host.fingerprint,
                  removeLabel: "Revoke") {
                confirm("Revoke this Mac’s pairing?", message: "Vamp Sync will ask for approval again next time you connect.",
                        label: "Revoke pairing") { Task { await trusted.forget(host) } }
            }
        }
        let shared = screenSharing.savedHosts.map { host in
            let address = "\(host.hostname):\(host.port)"
            return Entry(id: "screen-\(host.id)", name: host.displayName,
                  meta: Self.meta(host.usesSSHTunnel ? "Screen Sharing · SSH" : "Screen Sharing", lastUsed: host.lastConnected),
                  hostID: host.id, isKeyed: false,
                  detail: host.username.isEmpty ? address : "\(address)\n\(host.username)", copyValue: address,
                  edit: { editingScreenSharingHost = host }, removeLabel: "Forget") {
                confirm("Forget \(host.displayName)?",
                        message: "This removes the saved Mac, its SSH host-key pin, and any password stored in Apple Keychain.",
                        label: "Forget Mac") {
                    screenSharing.forgetHost(host.id)
                    pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
                }
            }
        }
        let companions = companion.savedAssistants.map { saved in
            Entry(id: "companion-\(saved.id)", name: saved.displayName, meta: "Vamp Companion",
                  detail: saved.address, copyValue: saved.address, removeLabel: "Forget") {
                confirm("Forget \(saved.displayName)?", message: "You’ll need its pairing code to connect again.",
                        label: "Forget Mac") { companion.forget(saved) }
            }
        }
        return sync + shared + companions
    }

    private var sshEntries: [Entry] {
        pinnedSSHHosts.map { pin in
            Entry(id: "ssh-\(pin.hostPort)", name: pin.hostPort, meta: "SSH",
                  detail: pin.fingerprint, copyValue: pin.fingerprint, removeLabel: "Reset") {
                confirm("Reset SSH host key for \(pin.hostPort)?",
                        message: "Vamp Control will trust the Mac’s new SSH host key the next time you connect. Only reset if you reinstalled macOS or reassigned this IP.",
                        label: "Reset Host Key") {
                    if let parsed = Self.parseHostPort(pin.hostPort) {
                        SSHTunnelKeyStore.clearPinnedFingerprint(host: parsed.host, port: parsed.port)
                    }
                    pinnedSSHHosts = SSHTunnelKeyStore.allPinnedFingerprints()
                }
            }
        }
    }

    private static func parseHostPort(_ value: String) -> (host: String, port: UInt16)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let remainder = trimmed[trimmed.index(after: close)...]
            guard !host.isEmpty, remainder.hasPrefix(":"),
                  let port = UInt16(remainder.dropFirst()), port > 0 else { return nil }
            return (host, port)
        }
        guard let colon = trimmed.lastIndex(of: ":") else { return nil }
        let host = String(trimmed[..<colon])
        // Reject bare IPv6 literals without brackets so we never split inside an IPv6 address.
        guard !host.isEmpty, !host.contains(":"),
              let port = UInt16(trimmed[trimmed.index(after: colon)...]), port > 0 else { return nil }
        return (host, port)
    }

    private static func meta(_ source: String, lastUsed: Date?) -> String {
        guard let lastUsed else { return source }
        // Its own line, so a long source never pushes half of the time onto the next one.
        return "\(source)\n\(lastUsed.formatted(.relative(presentation: .named)))"
    }

    /// Explains the lines only when both kinds are on the page.
    private func legend(for macs: [Entry]) -> LocalizedStringKey {
        showsDrawings && macs.contains(where: \.isKeyed) && macs.contains(where: { !$0.isKeyed })
            ? "Solid line: paired by fingerprint. Dotted line: saved sign-in only. Tap a Mac for details or to remove it."
            : "Tap a Mac for details or to remove it."
    }

    private func confirm(_ title: LocalizedStringKey, message: LocalizedStringKey, label: LocalizedStringKey,
                         action: @escaping () -> Void) {
        forgetDialogTitle = title
        forgetDialogMessage = message
        forgetConfirmLabel = label
        forgetAction = action
        showsForget = true
    }

    // MARK: Rows

    /// Drawings step aside at accessibility text sizes, where the words need the width.
    private var showsDrawings: Bool { !dynamicTypeSize.isAccessibilitySize }
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func deviceRow(hasMacs: Bool) -> some View {
        let entry = Entry(id: Self.deviceEntry, name: isPad ? String(localized: "This iPad") : String(localized: "This iPhone"),
                          meta: "\(deviceFingerprint.prefix(8)) … \(deviceFingerprint.suffix(8))",
                          detail: ControlConnectionProgress.grouped(deviceFingerprint), copyValue: deviceFingerprint,
                          removeLabel: "") {}
        return VStack(alignment: .leading, spacing: 0) {
            rowButton(entry) {
                // The name starts where the Macs' screens do.
                HStack(spacing: ControlTrustLine.trunkWidth - ControlDeviceDrawing.width) {
                    if showsDrawings { ControlDeviceDrawing(isPad: isPad) }
                    rowText(entry)
                }
            }
            if openEntry == entry.id {
                drawer(entry, note: "A Mac shows this fingerprint when it asks to approve this device. Approve only when they match.")
                    .padding(.leading, showsDrawings ? ControlTrustLine.trunkWidth : 0)
            }
        }
        .padding(.bottom, ControlDesign.stack)
        .background(alignment: .topLeading) {
            // The line leaves the bottom of the device and runs on into the first Mac.
            if showsDrawings {
                ControlTrustLine(start: ControlDeviceDrawing.height, elbow: nil).stroke(ControlDesign.ink, style: ControlTrustLine.solid)
            }
        }
    }

    private func macRow(_ entry: Entry, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            rowButton(entry) {
                HStack(spacing: ControlDesign.stack) {
                    if showsDrawings {
                        ControlMacDrawing(image: entry.hostID.flatMap { thumbnails.images[$0] })
                    }
                    rowText(entry)
                }
            }
            if openEntry == entry.id { drawer(entry) }
        }
        .padding(.leading, showsDrawings ? ControlTrustLine.trunkWidth : 0)
        .padding(.vertical, ControlDesign.stack)
        .background(alignment: .topLeading) {
            if showsDrawings {
                let elbow = ControlDesign.stack + ControlMacDrawing.screen.height / 2
                ZStack {
                    if !isLast { ControlTrustLine(start: 0, elbow: nil).stroke(ControlDesign.ink, style: ControlTrustLine.solid) }
                    ControlTrustLine(start: 0, elbow: elbow)
                        .stroke(ControlDesign.ink, style: entry.isKeyed ? ControlTrustLine.solid : ControlTrustLine.dashed)
                }
            }
        }
    }

    private func rowButton<Label: View>(_ entry: Entry, @ViewBuilder label: () -> Label) -> some View {
        let isOpen = openEntry == entry.id
        return Button {
            AppHaptics.selection()
            openEntry = isOpen ? nil : entry.id
        } label: {
            HStack(spacing: ControlDesign.gap) {
                label()
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.footnote.weight(.semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .frame(minHeight: ControlDesign.minTouchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(entry.name), \(entry.meta.replacingOccurrences(of: "\n", with: ", "))"))
        .accessibilityValue(isOpen ? Text("Expanded") : Text("Collapsed"))
        .accessibilityAddTraits(.isButton)
    }

    private func rowText(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: entry.name).font(.headline).foregroundStyle(ControlDesign.ink)
                .lineLimit(showsDrawings ? 1 : nil).truncationMode(.middle)
            Text(verbatim: entry.meta).font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
    }

    /// What a tap opens: the full code or address, then copy, edit and remove.
    private func drawer(_ entry: Entry, note: LocalizedStringKey? = nil) -> some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            Text(verbatim: entry.detail)
                .font(.system(.footnote, design: .monospaced)).foregroundStyle(ControlDesign.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let note {
                Text(note).font(.footnote).foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: ControlDesign.gap) {
                Button {
                    UIPasteboard.general.string = entry.copyValue
                    AppHaptics.selection()
                    UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
                } label: { ControlCapsule(title: "Copy", symbol: "doc.on.doc") }
                if let edit = entry.edit {
                    Button { AppHaptics.selection(); edit() } label: { ControlCapsule(title: "Edit") }
                }
                Spacer(minLength: 0)
                if entry.id != Self.deviceEntry {
                    Button(action: entry.remove) { ControlCapsule(title: entry.removeLabel, style: .end) }
                }
            }
            .buttonStyle(ControlPressStyle())
        }
        .padding(ControlDesign.stack)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass(radius: ControlDesign.innerRadius)
        .padding(.top, ControlDesign.stack)
        .transition(.opacity)
    }

    /// No Mac yet: the same drawing, with the Mac still an outline.
    private var emptyRow: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            HStack(spacing: ControlDesign.stack) {
                if showsDrawings { ControlMacDrawing(image: nil, isPlaceholder: true) }
                Text("No saved or paired Macs yet").font(.headline).foregroundStyle(ControlDesign.ink)
            }
            Text("Connect via built-in macOS Screen Sharing (passwords stay in Apple Keychain on this device) or pair with Vamp Sync by comparing fingerprints once. Saved and trusted Macs appear here so you can edit or remove them anytime.")
                .font(.subheadline).foregroundStyle(ControlDesign.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                AppHaptics.selection()
                showsPairingGuide = true
            } label: {
                ControlCapsule(title: "Setup & pairing guide", symbol: "book")
            }
            .buttonStyle(ControlPressStyle())
        }
        .padding(.leading, showsDrawings ? ControlTrustLine.trunkWidth : 0)
        .padding(.vertical, ControlDesign.stack)
        .background(alignment: .topLeading) {
            if showsDrawings {
                ControlTrustLine(start: 0, elbow: ControlDesign.stack + ControlMacDrawing.screen.height / 2)
                    .stroke(ControlDesign.secondary, style: ControlTrustLine.dashed)
            }
        }
    }
}

/// The line from this device to a Mac: straight down the trunk, then a rounded turn to its screen.
private struct ControlTrustLine: Shape {
    /// Where the trunk runs, under the middle of the device drawing.
    static var trunkX: CGFloat { ControlDeviceDrawing.width / 2 }
    static let trunkWidth: CGFloat = 48
    static let solid = StrokeStyle(lineWidth: 1.5, lineCap: .round)
    static let dashed = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1, 5])
    let start: CGFloat
    /// The height of the turn; nil runs straight to the bottom.
    let elbow: CGFloat?

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: Self.trunkX, y: start))
        guard let elbow else {
            path.addLine(to: CGPoint(x: Self.trunkX, y: max(rect.maxY, start)))
            return path
        }
        let radius: CGFloat = 12
        path.addLine(to: CGPoint(x: Self.trunkX, y: elbow - radius))
        path.addQuadCurve(to: CGPoint(x: Self.trunkX + radius, y: elbow), control: CGPoint(x: Self.trunkX, y: elbow))
        path.addLine(to: CGPoint(x: Self.trunkWidth, y: elbow))
        return path
    }
}

/// This iPhone or iPad in outline.
private struct ControlDeviceDrawing: View {
    static let width: CGFloat = 34
    static let height: CGFloat = 60
    var isPad = false
    var body: some View {
        RoundedRectangle(cornerRadius: isPad ? 5 : 8, style: .continuous)
            .fill(ControlDesign.plate)
            .overlay { ControlSymbol().fill(ControlDesign.ink).frame(width: 14, height: 14) }
            .overlay(alignment: .top) {
                if !isPad { Capsule().fill(ControlDesign.ink).frame(width: 9, height: 3).padding(.top, 5) }
            }
            .overlay { RoundedRectangle(cornerRadius: isPad ? 5 : 8, style: .continuous).strokeBorder(ControlDesign.ink, lineWidth: 1.5) }
            .frame(width: Self.width, height: isPad ? 46 : Self.height)
            .frame(height: Self.height, alignment: .bottom)
            .accessibilityHidden(true)
    }
}

/// A Mac as its screen: the last picture from this run, or hatching while it sleeps.
private struct ControlMacDrawing: View {
    static let screen = CGSize(width: 88, height: 56)
    let image: UIImage?
    var isPlaceholder = false
    var body: some View {
        let frame = RoundedRectangle(cornerRadius: 6, style: .continuous)
        VStack(spacing: 0) {
            ZStack {
                ControlDesign.plate
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                } else if !isPlaceholder {
                    Canvas { context, size in
                        var lines = Path()
                        for x in stride(from: -size.height, through: size.width, by: 6) {
                            lines.move(to: CGPoint(x: x, y: size.height)); lines.addLine(to: CGPoint(x: x + size.height, y: 0))
                        }
                        context.stroke(lines, with: .color(ControlDesign.ink.opacity(0.22)), lineWidth: 0.8)
                    }
                }
            }
            .frame(width: Self.screen.width, height: Self.screen.height)
            .clipShape(frame)
            .overlay {
                frame.strokeBorder(isPlaceholder ? ControlDesign.secondary : ControlDesign.ink,
                                   style: StrokeStyle(lineWidth: 1.5, dash: isPlaceholder ? [4, 3] : []))
            }
            Rectangle().fill(isPlaceholder ? ControlDesign.secondary : ControlDesign.ink).frame(width: 1.5, height: 6)
            Capsule().fill(isPlaceholder ? ControlDesign.secondary : ControlDesign.ink).frame(width: 28, height: 1.5)
        }
        .accessibilityHidden(true)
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
