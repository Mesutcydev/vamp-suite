import SwiftUI
import SharedModels

/// Interactive 4-step first-launch walkthrough for Vamp Control.
/// Skippable at any time and replayable from Settings or the Guide sheet.
struct ControlOnboardingView: View {
    let onFinish: (_ startAddMac: Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = 0
    private let totalSteps = 4

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TabView(selection: $step) {
                    welcomePage.tag(0)
                    macSetupPage.tag(1)
                    pairingPage.tag(2)
                    sessionPowersPage.tag(3)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: step)

                bottomBar
            }
            .background { ControlBackground() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ControlMono(text: "Step \(step + 1) of \(totalSteps)", size: 10)
                        .fixedSize()
                        .padding(.horizontal, 4)
                }
                .controlHorizontalOnly()

                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        AppHaptics.selection()
                        onFinish(false)
                    } label: {
                        Label("Skip", systemImage: "xmark")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .accessibilityIdentifier("control.onboarding.skip")
                }
            }
        }
        .tint(ControlDesign.accent)
        .interactiveDismissDisabled(false)
        .onChange(of: step) { _, newStep in
            let title: String
            switch newStep {
            case 0: title = String(localized: "Welcome. Step 1 of 4.")
            case 1: title = String(localized: "On your Mac. Step 2 of 4.")
            case 2: title = String(localized: "Connect. Step 3 of 4.")
            default: title = String(localized: "Once connected. Step 4 of 4.")
            }
            UIAccessibility.post(notification: .announcement, argument: title)
        }
    }

    // MARK: - Pages

    private var welcomePage: some View {
        onboardingPage(
            eyebrow: "PRIVATE REMOTE DESKTOP",
            title: "Your Mac, privately within reach.",
            subtitle: "Connect straight to built-in macOS Screen Sharing with nothing to install — or add Vamp Sync for H.264/HEVC, audio, single-app windows, and Terminal."
        ) {
            VStack(spacing: ControlDesign.inset) {
                HStack(spacing: ControlDesign.stack) {
                    diagramDevice(symbol: "iphone", label: "This device")
                    VStack(spacing: 4) {
                        Image(systemName: "lock.shield.fill")
                            .font(.title2)
                            .foregroundStyle(ControlDesign.available)
                        ControlMono(text: "Direct", size: 8.5, color: ControlDesign.available)
                    }
                    .frame(width: 64)
                    diagramDevice(symbol: "desktopcomputer", label: "Your Mac")
                }
                ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                    pillTag("No Mac app needed")
                    pillTag("No relay")
                    pillTag("LAN + Tailscale")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity)
            .controlGlass()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Direct, private connection between this device and your Mac via built-in Screen Sharing or Vamp Sync, over local Wi-Fi or Tailscale.")
        }
    }

    private var macSetupPage: some View {
        onboardingPage(
            eyebrow: "STEP 1 · ON YOUR MAC",
            title: "Use built-in Screen Sharing, or install Vamp Sync.",
            subtitle: "Connect straight to macOS Screen Sharing with nothing installed on your Mac — or add Vamp Sync for H.264/HEVC streaming, audio, single-app windows, and Terminal Mode."
        ) {
            VStack(alignment: .leading, spacing: ControlDesign.stack) {
                HStack(spacing: ControlDesign.stack) {
                    Image(systemName: "display")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(ControlDesign.ink)
                        .frame(width: 42, height: 42)
                        .controlGlass(radius: 12, emphasis: .control)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("macOS Screen Sharing")
                            .font(.headline)
                            .foregroundStyle(ControlDesign.ink)
                        ControlMono(text: "No Mac app needed · Wi-Fi or Tailscale", size: 9)
                    }
                    Spacer(minLength: 0)
                }

                Text("1. Open System Settings → General → Sharing on your Mac.\n2. Turn on Screen Sharing and click ⓘ to confirm your user is allowed.\n3. Sign in here with your Mac short username (not your Apple Account email) and login password.")
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ControlRule()

                let syncBadgeHeader = HStack(spacing: ControlDesign.stack) {
                    ControlGlassLogo(size: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Vamp Sync (Enhanced)")
                            .font(.headline)
                            .foregroundStyle(ControlDesign.ink)
                        ControlMono(text: "H.264/HEVC · Audio · Apps · Terminal", size: 9)
                    }
                }
                let getSyncLink = Link(destination: VampProductLinks.syncDownload) {
                    ControlCapsule(title: "Get Sync", symbol: "arrow.up.right")
                }
                .buttonStyle(ControlPressStyle())

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: ControlDesign.stack) {
                        syncBadgeHeader
                        Spacer(minLength: ControlDesign.gap)
                        getSyncLink
                    }
                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        syncBadgeHeader
                        getSyncLink
                    }
                }

                ControlRule()

                permissionRow(
                    symbol: "rectangle.dashed.badge.record",
                    title: "Screen Recording",
                    badge: "Vamp Sync",
                    detail: "Lets Vamp Sync capture your Mac’s desktop and windows."
                )
                permissionRow(
                    symbol: "cursorarrow.click.2",
                    title: "Accessibility",
                    badge: "Website Sync",
                    detail: "Enables remote mouse, keyboard, and shortcuts in Vamp Sync. The Mac App Store edition is View Only."
                )

                HStack {
                    Link("Compare Website vs. App Store Sync ↗", destination: VampProductLinks.syncEditions)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ControlDesign.secondary)
                    Spacer()
                }
            }
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlGlass()
        }
    }

    private var pairingPage: some View {
        onboardingPage(
            eyebrow: "STEP 2 · CONNECT",
            title: "Sign in directly, or pair once with a QR code.",
            subtitle: "On shared Wi-Fi, your Mac appears automatically for both built-in Screen Sharing and Vamp Sync. Away from home, connect over your private Tailscale network."
        ) {
            VStack(alignment: .leading, spacing: ControlDesign.stack) {
                pairingMethodRow(
                    symbol: "display",
                    title: "Built-in Screen Sharing (no Mac app)",
                    detail: "Tap your nearby Mac (or enter its vnc:// / .local / Tailscale IP) and sign in with your Mac short username and login password. Passwords stay in Apple Keychain on this device."
                )
                ControlRule()
                pairingMethodRow(
                    symbol: "qrcode.viewfinder",
                    title: "Vamp Sync QR code & fingerprint",
                    detail: "Using Vamp Sync? Scan the QR code in its menu bar, match fingerprints on both screens, and click Approve once. No Mac password needed afterward."
                )
                ControlRule()
                pairingMethodRow(
                    symbol: "network",
                    title: "Wi-Fi, Tailscale, or SSH tunnel",
                    detail: "Local Wi-Fi finds Macs automatically once Local Network is allowed. Tailscale reaches your Mac from anywhere with no port forwarding; SSH tunneling works when port 5900 is blocked."
                )
            }
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlGlass()
        }
    }

    private var sessionPowersPage: some View {
        onboardingPage(
            eyebrow: "STEP 3 · ONCE CONNECTED",
            title: "Desktop, single apps, and Terminal.",
            subtitle: "Control your Mac with natural gestures, switch to one app window, or open a persistent shell. Tap ? anytime for the full manual."
        ) {
            VStack(alignment: .leading, spacing: ControlDesign.stack) {
                pairingMethodRow(
                    symbol: "hand.tap",
                    title: "Natural touch gestures",
                    detail: "Tap to click, two-finger tap to right-click, two-finger drag to scroll, pinch to zoom, and touch-and-hold for drag-lock."
                )
                ControlRule()
                pairingMethodRow(
                    symbol: "macwindow",
                    title: "Desktop, Displays & Apps",
                    detail: "Switch monitors, stream a single Mac window via Apps, or tap Macs to minimize while keeping the stream live."
                )
                ControlRule()
                pairingMethodRow(
                    symbol: "pip.enter",
                    title: "Picture in Picture & Voice Dictation",
                    detail: "Float your Mac in Picture in Picture over other apps, or switch between Direct Touch, Trackpad, and on-device Voice Dictation in Screen Sharing."
                )
                ControlRule()
                pairingMethodRow(
                    symbol: "terminal",
                    title: "Terminal Mode & AI agents",
                    detail: "Enable Terminal Mode in Vamp Sync on your Mac, then open More → Tools → Terminal for shells and persistent agent sessions."
                )
            }
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlGlass()
        }
    }

    // MARK: - Chrome & Helpers

    private func onboardingPage<Visual: View>(
        eyebrow: LocalizedStringKey,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        @ViewBuilder visual: () -> Visual
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ControlDesign.section) {
                VStack(alignment: .leading, spacing: ControlDesign.gap) {
                    ControlMono(text: eyebrow, size: 10)
                    Text(title)
                        .font(.system(.title, design: .serif))
                        .foregroundStyle(ControlDesign.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, ControlDesign.gap)

                visual()
            }
            .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
            .padding(.horizontal, ControlDesign.gutter)
            .padding(.top, ControlDesign.inset)
            .padding(.bottom, ControlDesign.section)
            .frame(maxWidth: .infinity)
        }
    }

    private var bottomBar: some View {
        VStack(spacing: ControlDesign.stack) {
            HStack(spacing: 6) {
                ForEach(0..<totalSteps, id: \.self) { index in
                    Capsule()
                        .fill(index == step ? ControlDesign.ink : ControlDesign.ink.opacity(0.2))
                        .frame(width: index == step ? 22 : 7, height: 7)
                        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: step)
                }
            }
            .accessibilityHidden(true)

            let backButton = Button {
                AppHaptics.selection()
                step -= 1
            } label: {
                ControlCapsule(title: "Back", height: ControlDesign.minTouchTarget)
            }
            .buttonStyle(ControlPressStyle())

            Group {
                if step < totalSteps - 1 {
                    HStack(spacing: ControlDesign.stack) {
                        if step > 0 { backButton }
                        Spacer(minLength: 0)
                        ControlPrimaryButton(title: "Continue", symbol: "arrow.right") {
                            AppHaptics.selection()
                            step += 1
                        }
                        .accessibilityIdentifier("control.onboarding.next")
                    }
                } else {
                    let exploreButton = Button("Explore first") {
                        AppHaptics.selection()
                        onFinish(false)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .frame(minHeight: ControlDesign.minTouchTarget)
                    .padding(.horizontal, ControlDesign.gap)

                    let addMacButton = ControlPrimaryButton(title: "Add your Mac", symbol: "plus") {
                        AppHaptics.selection()
                        onFinish(true)
                    }
                    .accessibilityIdentifier("control.onboarding.addMac")

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: ControlDesign.stack) {
                            backButton
                            Spacer(minLength: ControlDesign.gap)
                            exploreButton
                            addMacButton
                        }
                        VStack(spacing: ControlDesign.gap) {
                            addMacButton
                            HStack(spacing: ControlDesign.stack) {
                                backButton
                                Spacer(minLength: 0)
                                exploreButton
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: ControlDesign.readableWidth)
        }
        .padding(.horizontal, ControlDesign.gutter)
        .padding(.top, ControlDesign.stack)
        .padding(.bottom, ControlDesign.inset)
        .frame(maxWidth: .infinity)
    }

    private func diagramDevice(symbol: String, label: LocalizedStringKey) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(ControlDesign.ink)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ControlDesign.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 84)
        .background(ControlDesign.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous))
    }

    private func pillTag(_ title: LocalizedStringKey) -> some View {
        ControlMono(text: title, size: 9, color: ControlDesign.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ControlDesign.ink.opacity(0.06), in: Capsule())
    }

    private func permissionRow(
        symbol: String,
        title: LocalizedStringKey,
        badge: LocalizedStringKey,
        detail: LocalizedStringKey
    ) -> some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ControlDesign.ink)
                .frame(width: 30, height: 30)
                .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: ControlDesign.gap) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                    ControlMono(text: badge, size: 8.5, color: ControlDesign.endInk)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ControlDesign.endFill, in: Capsule())
                }
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func pairingMethodRow(
        symbol: String,
        title: LocalizedStringKey,
        detail: LocalizedStringKey
    ) -> some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ControlDesign.ink)
                .frame(width: 32, height: 32)
                .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(ControlDesign.ink)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Step-by-step setup checklist shown on Home before the user has paired their first Mac
/// (or until dismissed). Automatically reflects real progress and adapts to Screen Sharing vs. Vamp Sync.
struct ControlSetupChecklist: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let hasDiscoveredMac: Bool
    let hasPairedMac: Bool
    let isRefreshing: Bool
    let onAddMac: (_ preferredSource: ControlMacSource?) -> Void
    let onRefresh: () -> Void
    let onOpenGuide: (ControlGuideTopic) -> Void
    let onDismiss: () -> Void

    private enum ChecklistMode: String, Hashable {
        case screenSharing
        case sync
    }

    @AppStorage(ControlGuidanceKeys.syncInstalled) private var syncInstalled = false
    @AppStorage("control.guidance.screenSharingEnabled") private var screenSharingEnabledOnMac = false
    @State private var mode: ChecklistMode = .screenSharing
    @State private var expandedStep: Int? = 1

    private var screenSharingStep1Done: Bool { screenSharingEnabledOnMac || hasDiscoveredMac || hasPairedMac }
    private var screenSharingStep2Done: Bool { hasDiscoveredMac || hasPairedMac }
    private var screenSharingStep3Done: Bool { hasPairedMac }

    private var syncStep1Done: Bool { syncInstalled || hasDiscoveredMac || hasPairedMac }
    private var syncStep2Done: Bool { hasPairedMac }
    private var syncStep3Done: Bool { hasDiscoveredMac || hasPairedMac }
    private var syncStep4Done: Bool { hasPairedMac }

    private var totalSteps: Int { mode == .screenSharing ? 3 : 4 }
    private var completedCount: Int {
        if mode == .screenSharing {
            return [screenSharingStep1Done, screenSharingStep2Done, screenSharingStep3Done].filter { $0 }.count
        }
        return [syncStep1Done, syncStep2Done, syncStep3Done, syncStep4Done].filter { $0 }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            HStack {
                ControlPrompt(command: "checklist", label: "Getting started · \(completedCount)/\(totalSteps)")
                Spacer()
                Button("Guide") { onOpenGuide(.setup) }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ControlDesign.secondary)
                        .frame(width: 28, height: 28)
                        .controlGlass(radius: 14, emphasis: .control)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ControlPressStyle())
                .accessibilityLabel("Dismiss setup checklist")
            }

            VStack(spacing: 0) {
                ControlChoiceRow(
                    key: "Connection mode",
                    selection: $mode,
                    options: [(.screenSharing, "Screen Sharing"), (.sync, "Vamp Sync")]
                )
                .padding(.vertical, ControlDesign.stack)

                ControlRule()

                if mode == .screenSharing {
                    screenSharingChecklistRows
                } else {
                    syncChecklistRows
                }
            }
            .padding(.horizontal, ControlDesign.inset)
            .controlGlass()
        }
    }

    @ViewBuilder
    private var screenSharingChecklistRows: some View {
        checklistRow(
            index: 1,
            isDone: screenSharingStep1Done,
            title: "Turn on macOS Screen Sharing",
            summary: "Nothing to install. Open System Settings → General → Sharing → Screen Sharing and click ⓘ to verify your user is allowed."
        ) {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                Text("Tip: If Remote Management is enabled, turn it off first (macOS doesn’t allow both at once).")
                    .font(.caption)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                    if !screenSharingStep1Done {
                        Button {
                            AppHaptics.selection()
                            withAnimation(reduceMotion ? nil : .snappy) {
                                screenSharingEnabledOnMac = true
                                expandedStep = 2
                            }
                        } label: {
                            ControlCapsule(title: "It’s turned on", symbol: "checkmark", height: ControlDesign.minTouchTarget)
                        }
                        .buttonStyle(ControlPressStyle())
                    }
                    Button {
                        onOpenGuide(.setup)
                    } label: {
                        ControlCapsule(title: "Full guide", symbol: "book", height: ControlDesign.minTouchTarget)
                    }
                    .buttonStyle(ControlPressStyle())
                }
            }
        }

        ControlRule().padding(.leading, 44)

        checklistRow(
            index: 2,
            isDone: screenSharingStep2Done,
            title: "Same Wi-Fi, Tailscale, or SSH",
            summary: "On the same Wi-Fi, your Mac appears automatically. Elsewhere, use your Mac’s Tailscale 100.x IP or vnc:// address."
        ) {
            ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                Button(action: onRefresh) {
                    ControlCapsule(title: isRefreshing ? "Looking…" : "Look nearby", symbol: "arrow.clockwise")
                }
                .buttonStyle(ControlPressStyle())
                .disabled(isRefreshing)

                Button {
                    onOpenGuide(.troubleshooting)
                } label: {
                    ControlCapsule(title: "Not showing up?", symbol: "questionmark")
                }
                .buttonStyle(ControlPressStyle())
            }
        }

        ControlRule().padding(.leading, 44)

        checklistRow(
            index: 3,
            isDone: screenSharingStep3Done,
            title: "Sign in with your Mac account",
            summary: "Use your Mac short username (Finder → Go → Home or `whoami`) and login password. Passwords stay in Apple Keychain."
        ) {
            Button {
                onAddMac(.screenSharing)
            } label: {
                ControlCapsule(title: "Connect via Screen Sharing", symbol: "arrow.right")
            }
            .buttonStyle(ControlPressStyle())
        }
    }

    @ViewBuilder
    private var syncChecklistRows: some View {
        checklistRow(
            index: 1,
            isDone: syncStep1Done,
            title: "Install Vamp Sync on your Mac",
            summary: "Adds hardware H.264/HEVC video, Mac audio, single-app windows, and persistent Terminal Mode."
        ) {
            ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                Link(destination: VampProductLinks.syncDownload) {
                    ControlCapsule(title: "Get Vamp Sync", symbol: "arrow.up.right")
                }
                .buttonStyle(ControlPressStyle())
                if !syncStep1Done {
                    Button {
                        AppHaptics.selection()
                        withAnimation(reduceMotion ? nil : .snappy) {
                            syncInstalled = true
                            expandedStep = 2
                        }
                    } label: {
                        ControlCapsule(title: "Already installed", symbol: "checkmark")
                    }
                    .buttonStyle(ControlPressStyle())
                }
            }
        }

        ControlRule().padding(.leading, 44)

        checklistRow(
            index: 2,
            isDone: syncStep2Done,
            title: "Allow macOS permissions",
            summary: "Grant Screen Recording in System Settings (and Accessibility on website Sync for mouse and keyboard control)."
        ) {
            Button {
                onOpenGuide(.setup)
            } label: {
                ControlCapsule(title: "Permission guide", symbol: "book")
            }
            .buttonStyle(ControlPressStyle())
        }

        ControlRule().padding(.leading, 44)

        checklistRow(
            index: 3,
            isDone: syncStep3Done,
            title: "Same Wi-Fi or Tailscale",
            summary: "Nearby Macs appear on shared Wi-Fi. Use Tailscale to connect remotely."
        ) {
            ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                Button(action: onRefresh) {
                    ControlCapsule(title: isRefreshing ? "Looking…" : "Look nearby", symbol: "arrow.clockwise")
                }
                .buttonStyle(ControlPressStyle())
                .disabled(isRefreshing)

                Button {
                    onOpenGuide(.troubleshooting)
                } label: {
                    ControlCapsule(title: "Not showing up?", symbol: "questionmark")
                }
                .buttonStyle(ControlPressStyle())
            }
        }

        ControlRule().padding(.leading, 44)

        checklistRow(
            index: 4,
            isDone: syncStep4Done,
            title: "Pair & approve this device",
            summary: "Scan Vamp Sync’s QR code or tap your Mac, then verify the fingerprint on your Mac."
        ) {
            Button {
                onAddMac(.sync)
            } label: {
                ControlCapsule(title: "Pair with Vamp Sync", symbol: "plus")
            }
            .buttonStyle(ControlPressStyle())
        }
    }

    private func checklistRow<Actions: View>(
        index: Int,
        isDone: Bool,
        title: LocalizedStringKey,
        summary: LocalizedStringKey,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        let isExpanded = expandedStep == index
        return VStack(alignment: .leading, spacing: ControlDesign.gap) {
            Button {
                AppHaptics.selection()
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    expandedStep = isExpanded ? nil : index
                }
            } label: {
                HStack(alignment: .center, spacing: ControlDesign.stack) {
                    ZStack {
                        if isDone {
                            Circle()
                                .fill(ControlDesign.available.opacity(0.16))
                                .frame(width: 24, height: 24)
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(ControlDesign.available)
                        } else {
                            Circle()
                                .strokeBorder(ControlDesign.ink.opacity(0.28), lineWidth: 1.2)
                                .frame(width: 24, height: 24)
                            Text(verbatim: "\(index)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ControlDesign.secondary)
                        }
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isDone ? ControlDesign.secondary : ControlDesign.ink)
                            .strikethrough(isDone, color: ControlDesign.secondary.opacity(0.6))
                        Text(summary)
                            .font(.footnote)
                            .foregroundStyle(ControlDesign.secondary)
                            .lineLimit(isExpanded ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ControlDesign.secondary.opacity(0.7))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.vertical, ControlDesign.stack)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isDone ? Text("Completed") : Text("Not completed"))
            .accessibilityHint("Double-tap to show or hide actions")

            if isExpanded {
                actions()
                    .padding(.leading, 36)
                    .padding(.bottom, ControlDesign.stack)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

#Preview("Onboarding · Light") {
    ControlOnboardingView(onFinish: { _ in })
        .preferredColorScheme(.light)
}

#Preview("Onboarding · Dark") {
    ControlOnboardingView(onFinish: { _ in })
        .preferredColorScheme(.dark)
}

#Preview("Setup Checklist") {
    ScrollView {
        ControlSetupChecklist(
            hasDiscoveredMac: false,
            hasPairedMac: false,
            isRefreshing: false,
            onAddMac: { _ in },
            onRefresh: {},
            onOpenGuide: { _ in },
            onDismiss: {}
        )
        .padding(ControlDesign.gutter)
    }
    .background { ControlBackground() }
}
