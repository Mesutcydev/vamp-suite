import SwiftUI
import ScreenSharingRFB
import SharedModels

/// Persistent flags for Vamp Control's onboarding, setup checklist, and contextual tips.
enum ControlGuidanceKeys {
    static let onboardingCompleted = "control.guidance.onboardingCompleted"
    static let checklistDismissed = "control.guidance.checklistDismissed"
    static let sessionTipSeen = "control.guidance.sessionTipSeen"
    static let screenSharingTipSeen = "control.guidance.screenSharingTipSeen"
    static let terminalTipSeen = "control.guidance.terminalTipSeen"
    static let screenSharingEnabled = "control.guidance.screenSharingEnabled"
    static let syncInstalled = "control.promo.syncInstalled"

    static func resetTips() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: checklistDismissed)
        defaults.set(false, forKey: sessionTipSeen)
        defaults.set(false, forKey: screenSharingTipSeen)
        defaults.set(false, forKey: terminalTipSeen)
        defaults.set(false, forKey: screenSharingEnabled)
        defaults.set(false, forKey: syncInstalled)
    }
}

enum ControlGuideTopic: String, CaseIterable, Identifiable {
    case setup
    case controls
    case terminal
    case troubleshooting

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .setup: "Setup"
        case .controls: "Controls"
        case .terminal: "Terminal"
        case .troubleshooting: "Fixes"
        }
    }

    var heading: LocalizedStringKey {
        switch self {
        case .setup: "Setup & Pairing"
        case .controls: "Gestures & Controls"
        case .terminal: "Terminal & AI Agents"
        case .troubleshooting: "Troubleshooting & Settings"
        }
    }

    var symbol: String {
        switch self {
        case .setup: "link"
        case .controls: "hand.tap"
        case .terminal: "terminal"
        case .troubleshooting: "wrench.and.screwdriver"
        }
    }
}

/// Searchable, categorized manual for Vamp Control. Matches the app's ink-and-glass language
/// and can open straight to the section relevant to where the user tapped Help.
struct ControlGuideView: View {
    var initialTopic: ControlGuideTopic = .setup
    var onAddMac: (() -> Void)?
    var onReplayWalkthrough: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedTopic: ControlGuideTopic
    @State private var query = ""

    init(
        initialTopic: ControlGuideTopic = .setup,
        onAddMac: (() -> Void)? = nil,
        onReplayWalkthrough: (() -> Void)? = nil
    ) {
        self.initialTopic = initialTopic
        self.onAddMac = onAddMac
        self.onReplayWalkthrough = onReplayWalkthrough
        _selectedTopic = State(initialValue: initialTopic)
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredItems: [ControlGuideArticle] {
        guard !trimmedQuery.isEmpty else { return [] }
        let needle = trimmedQuery.lowercased()
        return ControlGuideArticle.all.filter { article in
            article.title.lowercased().contains(needle)
                || article.summary.lowercased().contains(needle)
                || article.keywords.contains(where: { $0.contains(needle) })
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ControlDesign.section) {
                    header
                    searchField

                    if !trimmedQuery.isEmpty {
                        searchResultsSection
                    } else {
                        topicBar
                        topicContent
                    }

                    quickActionsSection
                }
                .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background { ControlBackground() }
            .navigationBarTitleDisplayMode(.inline)
            #if SCREENSHOTS
            .modifier(DisableDuoVerticalBarModifier())
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .tint(ControlDesign.accent)
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            ControlMono(text: "Vamp Control Manual", size: 10)
            Text("Guide & Help")
                .font(.system(.title, design: .serif))
                .foregroundStyle(ControlDesign.ink)
                .accessibilityAddTraits(.isHeader)
            Text("Everything you need to connect, control your Mac, and use Terminal Mode.")
                .font(.subheadline)
                .foregroundStyle(ControlDesign.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, ControlDesign.inset)
    }

    private var searchField: some View {
        HStack(spacing: ControlDesign.gap) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ControlDesign.secondary)
                .accessibilityHidden(true)
            TextField("Search Screen Sharing, whoami, SSH, Tailscale, Terminal…", text: $query)
                .font(.subheadline)
                .foregroundStyle(ControlDesign.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("control.guide.search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(ControlDesign.secondary)
                        .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, ControlDesign.inset)
        .frame(minHeight: ControlDesign.lineHeight)
        .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
    }

    private var topicBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: ControlDesign.gap) {
                ForEach(ControlGuideTopic.allCases) { topic in
                    let isSelected = selectedTopic == topic
                    Button {
                        AppHaptics.selection()
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            selectedTopic = topic
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: topic.symbol)
                                .font(.caption.weight(.semibold))
                            Text(topic.title)
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(isSelected ? ControlDesign.buttonInk : ControlDesign.ink)
                        .padding(.horizontal, ControlDesign.inset - 2)
                        .frame(minHeight: ControlDesign.buttonHeight)
                        .background(
                            isSelected ? ControlDesign.accent : Color.clear,
                            in: Capsule()
                        )
                        .modifier(GuideTopicGlass(isSelected: isSelected))
                    }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private var topicContent: some View {
        switch selectedTopic {
        case .setup:
            setupContent
        case .controls:
            controlsContent
        case .terminal:
            terminalContent
        case .troubleshooting:
            troubleshootingContent
        }
    }

    // MARK: - Search Results

    @ViewBuilder
    private var searchResultsSection: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlPrompt(command: "grep guide", label: "Results · \(filteredItems.count)")
            if filteredItems.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No matching guide topics")
                        .font(.headline)
                        .foregroundStyle(ControlDesign.ink)
                    Text("Try searching for \"Screen Sharing\", \"PiP\", \"SSH\", \"Tailscale\", \"right-click\", \"Terminal\", or \"View Only\".")
                        .font(.subheadline)
                        .foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(ControlDesign.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .controlGlass()
            } else {
                VStack(spacing: ControlDesign.stack) {
                    ForEach(filteredItems) { article in
                        ControlGuideArticleCard(article: article, showsTopicTag: true)
                    }
                }
            }
        }
    }

    // MARK: - Setup & Pairing

    private var setupContent: some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "choose", label: "Which connection mode should I use?")
                ControlConnectionComparisonCard()
            }

            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "screensharing", label: "Built-in macOS Screen Sharing (no Mac app)")
                VStack(spacing: 0) {
                    ControlGuideStepRow(
                        number: "01",
                        title: "Turn on Screen Sharing on your Mac",
                        detail: "Open System Settings → General → Sharing and turn on Screen Sharing. Click ⓘ and confirm “Allow access for” includes your Mac account. Tip: if Remote Management is on, turn it off first (macOS only allows one at a time)."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "02",
                        title: "Find your Mac’s address & short username",
                        detail: "On the same Wi-Fi, your Mac appears automatically. Elsewhere, copy the vnc:// address shown inside Screen Sharing → ⓘ (or use your Tailscale 100.x IP). Use your short username — NOT your Apple Account email or full name. In Finder, press ⇧⌘H (Go → Home) to see your short name next to the house icon."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "03",
                        title: "Sign in directly — passwords stay in Keychain",
                        detail: "Pick Mac Account (recommended) for Apple’s encrypted sign-in — it even works at the macOS Lock Screen. Passwords are saved strictly on this device in Apple Keychain and never sync via iCloud. Only switch to VNC Password if you enabled legacy VNC password access in Screen Sharing → ⓘ → Computer Settings."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "04",
                        title: "Optional: SSH Tunnel when port 5900 is blocked",
                        detail: "Skip this on home Wi-Fi or Tailscale. If a corporate or hotel network blocks port 5900, enable Remote Login in macOS Sharing settings, copy Vamp Control’s Ed25519 key into ~/.ssh/authorized_keys, and turn on Connect over SSH tunnel."
                    )
                }
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()

                VStack(alignment: .leading, spacing: ControlDesign.gap) {
                    ControlMono(text: "Quick Mac Terminal commands (tap to copy)", size: 9.5)
                        .padding(.leading, ControlDesign.inset)
                    ControlCopyCommandChip(label: "Mac short username", command: "whoami")
                    ControlCopyCommandChip(label: "Local .local hostname", command: "scutil --get LocalHostName")
                    ControlCopyCommandChip(label: "Wi-Fi IP address (Apple Silicon / modern Macs)", command: "ipconfig getifaddr en0")
                    ControlCopyCommandChip(label: "Tailscale private IP", command: "tailscale ip -4")
                    ControlCopyCommandChip(
                        label: "Authorize this device’s SSH key on your Mac",
                        command: "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' '\(SSHTunnelKeyStore.authorizedKeysLine())' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
                    )
                }
            }

            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "setup", label: "Enhanced setup with Vamp Sync")
                VStack(spacing: 0) {
                    ControlGuideStepRow(
                        number: "01",
                        title: "Install Vamp Sync on your Mac",
                        detail: "Vamp Sync lives in your Mac’s menu bar and streams your desktop or single app windows. The free website edition supports full mouse, keyboard, and Terminal control; the Mac App Store edition is View Only."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "02",
                        title: "Allow macOS permissions",
                        detail: "Grant Screen Recording in System Settings so your Mac can share its display. On the website edition, also grant Accessibility for remote clicks, scrolling, and typing."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "03",
                        title: "Connect over Wi-Fi or Tailscale",
                        detail: "On the same Wi-Fi, your Mac appears automatically. To reach your Mac from anywhere without port forwarding or cloud relays, sign into Tailscale on both devices and use the Mac’s 100.x Tailscale IP or MagicDNS name."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "04",
                        title: "Pair & verify fingerprints once",
                        detail: "Tap Add a Mac, scan Vamp Sync’s QR code (or choose a nearby Mac), compare the fingerprint shown on both devices, and click Approve on your Mac."
                    )
                }
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()
            }

            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "trust", label: "How trust stays private")
                ControlGuideInfoCard(
                    symbol: "checkmark.shield",
                    tint: ControlDesign.available,
                    title: "Peer-approved · no account or relay",
                    detail: "Each device creates its own local keypair. Check this device’s fingerprint anytime in the Trusted tab, and revoke any Mac there if you want it to ask for approval again."
                )
            }
        }
    }

    // MARK: - Gestures & Controls

    private var controlsContent: some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "touch", label: "Touch gestures on your Mac’s screen")
                VStack(spacing: 0) {
                    ControlGestureRow(symbol: "hand.tap", title: "Tap", detail: "Left-click where you tap.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "hand.tap.fill", title: "Double-tap", detail: "Double-click to open files or select words.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "hand.point.up.left", title: "Two-finger tap", detail: "Right-click to open context menus.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "hand.raised", title: "Three-finger tap", detail: "Middle-click (great for opening links in new tabs).")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "hand.draw", title: "One-finger drag", detail: "Move the cursor or drag items across the screen.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "hand.point.down", title: "Touch and hold", detail: "Toggle drag-lock to highlight text or move windows smoothly.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "arrow.up.arrow.down", title: "Two-finger drag", detail: "Scroll with inertia — or pan around when zoomed in.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Pinch", detail: "Zoom in up to 5× around your fingers. Pinch back to snap to 1×.")
                }
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()
            }

            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "bar", label: "Session bar & tools")
                VStack(spacing: 0) {
                    ControlGestureRow(symbol: "chevron.left", title: "Macs", detail: "In Vamp Sync, returns to Home while keeping your session live (tap the live preview card to jump back in, or End to disconnect). In built-in Screen Sharing, tapping End disconnects immediately.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "keyboard", title: "Keyboard", detail: "Type with the iOS keyboard, sticky ⌘ ⌥ ⌃ ⇧ modifiers, and Mac shortcuts.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "display.2", title: "Displays", detail: "Switch between connected Mac monitors, or Show all displays to jump via live thumbnails.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "macwindow", title: "Apps", detail: "Switch from the full desktop to streaming a single Mac app window on the same session.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "ellipsis", title: "More menu", detail: "Picture in Picture, Picture sizing (Fit / Fill / Reset zoom / Screenshot), Tools (Terminal, Annotate, Clipboard), Bluetooth mouse & keyboard, audio mute, stats, and Hide controls.")
                }
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()
            }

            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "pip", label: "Picture in Picture & floating view")
                ControlGuideInfoCard(
                    symbol: "pip.enter",
                    tint: ControlDesign.ink,
                    title: "Keep watching your Mac in other apps",
                    detail: "Open More → Picture in Picture in Sync, Apps, or Screen Sharing — or swipe home with Auto Picture in Picture enabled in Settings. Tap Pause inside PiP to freeze the frame and mute audio, or tap Restore to jump back in. Auto-PiP pauses automatically while App Lock is enabled."
                )
            }

            ControlGuideInfoCard(
                symbol: "magicmouse",
                tint: ControlDesign.ink,
                title: "Bluetooth mouse, keyboard & foldables",
                detail: "Pair a Bluetooth mouse or keyboard with your iPhone or iPad for desktop-style pointer hover and typing. On a half-folded foldable, the screen sits above the crease and a laptop-style trackpad sits below."
            )
        }
    }

    // MARK: - Terminal & AI Agents

    private var terminalContent: some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "terminal", label: "Using Terminal Mode")
                VStack(spacing: 0) {
                    ControlGuideStepRow(
                        number: "01",
                        title: "Enable Terminal Mode on your Mac",
                        detail: "For safety, shells are opt-in and checked on your Mac for every command. Turn on Terminal Mode in Vamp Sync’s menu bar before opening Terminal here."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "02",
                        title: "Open it during any session",
                        detail: "While connected to your Mac, open More → Tools → Terminal in the session bar."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "03",
                        title: "Command bar vs. Raw terminal",
                        detail: "Use the ⋯ menu in Terminal to switch views. Command bar lets you compose and paste cleanly on small screens; Raw terminal sends keystrokes directly for full-screen TUIs like vim, htop, or Claude Code."
                    )
                    ControlRule().padding(.leading, 44)
                    ControlGuideStepRow(
                        number: "04",
                        title: "Special keys & AI helpers",
                        detail: "Scroll the accessory strip for sticky ctrl, esc, tab, ⌃C, arrows, ⌃D, ⌃Z, and paste. Tap ⋯ → Explain output to summarize recent terminal output or Copy transcript."
                    )
                }
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()
            }

            ControlGuideInfoCard(
                symbol: "bolt.shield",
                tint: ControlDesign.available,
                title: "Persistent sessions & AI coding agents",
                detail: "If your network drops, Vamp detaches your phone without killing running shells on the Mac. For long-running work or AI agents (Claude, Codex, OpenCode, Aider, Gemini), run inside tmux or launch with `vamp terminal agent <name>` so you can reattach from any device."
            )
        }
    }

    // MARK: - Troubleshooting

    private var troubleshootingContent: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlPrompt(command: "doctor", label: "Common questions & fixes")
            VStack(spacing: ControlDesign.stack) {
                ForEach(ControlGuideArticle.troubleshootingItems) { article in
                    ControlGuideArticleCard(article: article, showsTopicTag: false)
                }
            }
        }
    }

    // MARK: - Quick Actions

    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlPrompt(command: "next", label: "Quick actions")
            VStack(spacing: 0) {
                if let onAddMac {
                    Button {
                        dismiss()
                        onAddMac()
                    } label: {
                        ControlValueRow(key: "Add a Mac", value: "+")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                }
                if let onReplayWalkthrough {
                    Button {
                        dismiss()
                        onReplayWalkthrough()
                    } label: {
                        ControlValueRow(key: "Replay Welcome Walkthrough", value: "→")
                    }
                    .buttonStyle(ControlRowPressStyle())
                    ControlRule()
                }
                Link(destination: VampProductLinks.syncDownload) {
                    ControlValueRow(key: "Get Vamp Sync for Mac", value: "↗")
                }
                .buttonStyle(ControlRowPressStyle())
                ControlRule()
                Link(destination: VampProductLinks.syncEditions) {
                    ControlValueRow(key: "Compare Website vs. App Store Sync", value: "↗")
                }
                .buttonStyle(ControlRowPressStyle())
                ControlRule()
                Link(destination: VampProductLinks.support) {
                    ControlValueRow(key: "Report an Issue or Ask for Help", value: "↗")
                }
                .buttonStyle(ControlRowPressStyle())
            }
            .font(.body)
            .padding(.horizontal, ControlDesign.inset)
            .controlGlass()
        }
    }
}

private struct GuideTopicGlass: ViewModifier {
    let isSelected: Bool
    func body(content: Content) -> some View {
        if isSelected {
            content
        } else {
            content.controlGlass(radius: 18, interactive: true, emphasis: .control)
        }
    }
}

private struct ControlGuideStepRow: View {
    let number: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Text(verbatim: number)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(ControlDesign.endInk)
                .frame(width: 28, height: 28)
                .background(ControlDesign.endFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(ControlDesign.ink)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, ControlDesign.inset - 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ControlGestureRow: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ControlDesign.ink)
                .frame(width: 28, height: 28)
                .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.ink)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, ControlDesign.stack)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ControlGuideInfoCard: View {
    let symbol: String
    let tint: Color
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 36, height: 36)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(ControlDesign.ink)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
        .accessibilityElement(children: .combine)
    }
}

private struct ControlGuideArticle: Identifiable {
    let id: String
    let topic: ControlGuideTopic
    let symbol: String
    let title: String
    let summary: String
    let keywords: [String]

    static let troubleshootingItems: [ControlGuideArticle] = [
        ControlGuideArticle(
            id: "not-found",
            topic: .troubleshooting,
            symbol: "wifi.exclamationmark",
            title: String(localized: "Mac doesn’t appear nearby"),
            summary: String(localized: "For built-in Screen Sharing, verify System Settings → General → Sharing → Screen Sharing is on and your Mac is awake. For Vamp Sync, make sure Sync is open in your Mac’s menu bar. Check iOS Settings → Vamp Control → Local Network is enabled and both devices share the same Wi-Fi. Away from home, use Tailscale and connect with your Mac’s 100.x IP."),
            keywords: ["wifi", "lan", "bonjour", "discover", "nearby", "missing", "offline", "local network", "tailscale", "screen sharing", "5900", "rfb", "vnc"]
        ),
        ControlGuideArticle(
            id: "remote-management-conflict",
            topic: .troubleshooting,
            symbol: "switch.2",
            title: String(localized: "Screen Sharing toggle is grayed out (Remote Management)"),
            summary: String(localized: "macOS doesn’t allow Screen Sharing and Remote Management (ARD) to run at the same time. In System Settings → General → Sharing, turn off Remote Management so you can turn on Screen Sharing — or keep Remote Management on and click ⓘ → Computer Settings to confirm your user has Control access."),
            keywords: ["remote management", "ard", "grayed out", "greyed out", "disabled", "sharing", "screen sharing", "conflict", "toggle"]
        ),
        ControlGuideArticle(
            id: "screensharing-auth",
            topic: .troubleshooting,
            symbol: "person.badge.key",
            title: String(localized: "Screen Sharing username & password rejected"),
            summary: String(localized: "Use your Mac’s short account username (not your Apple Account email or full name) and regular macOS login password under Mac Account. To check your short name without Terminal, open Finder → Go → Home (⇧⌘H) and read the folder name next to the house icon, or run `whoami` in Terminal. Also click Screen Sharing → ⓘ on your Mac and confirm your user is allowed. Only pick VNC Password if you enabled “VNC viewers may control screen with password”."),
            keywords: ["screen sharing", "vnc", "rfb", "username", "short name", "apple id", "email", "password", "auth", "whoami", "login", "rejected"]
        ),
        ControlGuideArticle(
            id: "firewall-sleep",
            topic: .troubleshooting,
            symbol: "flame",
            title: String(localized: "Connection refused, firewall, or Mac asleep"),
            summary: String(localized: "If port 5900 is refused, confirm Screen Sharing is turned on and check System Settings → Network → Firewall → Options: make sure “Block all incoming connections” is off and Screen Sharing is allowed. If a sleeping Mac won’t respond, wake it or turn on “Wake for network access” in macOS Battery / Energy settings."),
            keywords: ["firewall", "refused", "5900", "port", "sleep", "asleep", "timeout", "wake", "screen sharing"]
        ),
        ControlGuideArticle(
            id: "view-only",
            topic: .troubleshooting,
            symbol: "eye",
            title: String(localized: "Can see my Mac, but can’t click or type"),
            summary: String(localized: "In built-in Screen Sharing, check whether the VIEW ONLY badge is shown at the top (tap it to enable control) or long-press the Mac on Home → Edit Connection to turn off View only; also check macOS Screen Sharing → ⓘ doesn’t restrict your user to Observe only. In Vamp Sync, verify View only is off in Settings, you’re running the free website edition (the Mac App Store edition is View Only), and Accessibility is granted in macOS System Settings."),
            keywords: ["view only", "accessibility", "click", "type", "input", "app store", "sandbox", "keyboard", "mouse", "observe", "screen sharing"]
        ),
        ControlGuideArticle(
            id: "remote-unlock",
            topic: .troubleshooting,
            symbol: "lock.open",
            title: String(localized: "Mac is locked (Lock Screen & Remote Unlock)"),
            summary: String(localized: "Built-in macOS Screen Sharing lets you sign in and unlock right at the macOS Lock Screen or Login Window (as long as the Mac is awake). In Vamp Sync, enter your Mac login password in the unlock prompt on full-control hosts; on View Only hosts, unlock directly on your Mac and tap Refresh."),
            keywords: ["lock", "unlock", "password", "login", "screen", "screen sharing"]
        ),
        ControlGuideArticle(
            id: "wake-mac",
            topic: .troubleshooting,
            symbol: "sun.max",
            title: String(localized: "Waking a sleeping Mac (Wake-on-LAN)"),
            summary: String(localized: "Long-press an offline local Vamp Sync Mac on Home and choose Wake Mac. Wake-on-LAN works over local networks (most reliably on Ethernet). For Wi-Fi Macs that sleep deeply, turn on “Wake for network access” in macOS settings or Keep Mac Awake in Vamp Sync."),
            keywords: ["wake", "wol", "sleep", "offline", "ethernet", "wifi", "awake"]
        ),
        ControlGuideArticle(
            id: "performance",
            topic: .troubleshooting,
            symbol: "gauge.with.dots.needle.67percent",
            title: String(localized: "Lag, blurriness, or battery usage"),
            summary: String(localized: "In built-in Screen Sharing, open the in-session ⋯ menu → Quality and choose Balanced or Data Saver, or switch to Vamp Sync for hardware H.264/HEVC video. In Vamp Sync, open Settings → Sync streaming to choose Balanced or Eco quality or turn on Low power mode. Turn on Stats to check live FPS and bandwidth."),
            keywords: ["lag", "slow", "fps", "latency", "quality", "eco", "balanced", "sharp", "full", "data saver", "battery", "low power", "stats", "screen sharing"]
        ),
        ControlGuideArticle(
            id: "controls-hidden",
            topic: .troubleshooting,
            symbol: "eye.slash",
            title: String(localized: "Bring back hidden session controls"),
            summary: String(localized: "If you chose Hide controls / Hide Toolbar from the More menu, tap the small semi-transparent eye button in the bottom-right corner of the stream to reveal the bar again."),
            keywords: ["hide", "controls", "toolbar", "bar", "eye", "missing", "menu", "disconnect"]
        ),
        ControlGuideArticle(
            id: "app-lock",
            topic: .troubleshooting,
            symbol: "faceid",
            title: String(localized: "App Lock & privacy cover"),
            summary: String(localized: "Enable App Lock in Settings to require Face ID or your passcode before opening Vamp Control. While enabled, Vamp also hides your Mac’s live screen from the iOS app switcher snapshot and pauses Picture in Picture."),
            keywords: ["face id", "passcode", "lock", "privacy", "security", "switcher", "pip"]
        ),
        ControlGuideArticle(
            id: "pip-help",
            topic: .troubleshooting,
            symbol: "pip.enter",
            title: String(localized: "Picture in Picture won’t start or auto-start"),
            summary: String(localized: "Wait for the first live frame to appear before tapping More → Picture in Picture. Auto Picture in Picture can be toggled in Settings and is automatically paused while App Lock is enabled so your Mac never floats over other apps without Face ID."),
            keywords: ["pip", "picture in picture", "floating", "background", "auto", "app lock"]
        ),
        ControlGuideArticle(
            id: "ssh-tunnel",
            topic: .troubleshooting,
            symbol: "key.fill",
            title: String(localized: "Screen Sharing over an SSH tunnel & host keys"),
            summary: String(localized: "You don’t need an SSH tunnel on home Wi-Fi or Tailscale. If port 5900 is blocked, turn on Remote Login in macOS System Settings → General → Sharing (confirm your user is allowed), copy Vamp Control’s Ed25519 key into ~/.ssh/authorized_keys, and enable Connect over SSH tunnel. Vamp Control pins your Mac’s SSH host key on first connect (TOFU); if you reinstall macOS and see a host-key warning, verify the new fingerprint in the prompt or clear pinned SSH keys in Settings → Paired Macs."),
            keywords: ["ssh", "tunnel", "port 22", "port 5900", "remote login", "authorized_keys", "key", "host key", "fingerprint", "tofu", "mismatch"]
        )
    ]

    static let all: [ControlGuideArticle] = [
        ControlGuideArticle(
            id: "screensharing-setup",
            topic: .setup,
            symbol: "display",
            title: String(localized: "Built-in macOS Screen Sharing (no Mac app needed)"),
            summary: String(localized: "Turn on System Settings → General → Sharing → Screen Sharing on your Mac (confirm your user is allowed under ⓘ). Back in Vamp Control, tap your nearby Mac on Wi-Fi or paste its vnc:// / .local / Tailscale IP, then sign in with your Mac short username (Finder → Go → Home or `whoami`) and login password. Passwords stay on this device in Apple Keychain."),
            keywords: ["screen sharing", "no app", "hostless", "vnc", "rfb", "5900", "setup", "whoami", "local", "keychain", "mac account", "built-in"]
        ),
        ControlGuideArticle(
            id: "install-sync",
            topic: .setup,
            symbol: "arrow.down.app",
            title: String(localized: "Install Vamp Sync & macOS permissions"),
            summary: String(localized: "Install Vamp Sync on your Mac for hardware H.264/HEVC video, Mac audio, single-app windows, and Terminal Mode. Grant Screen Recording (required) plus Accessibility (website edition, for pointer and keyboard control). The Mac App Store edition is View Only."),
            keywords: ["install", "sync", "permissions", "screen recording", "accessibility", "setup", "editions", "audio", "h264"]
        ),
        ControlGuideArticle(
            id: "tailscale-lan",
            topic: .setup,
            symbol: "network",
            title: String(localized: "Local Wi-Fi vs. Tailscale"),
            summary: String(localized: "Same Wi-Fi discovers both Screen Sharing and Vamp Sync Macs automatically. For remote access from anywhere without port forwarding or cloud relays, install Tailscale on both devices and connect using your Mac’s 100.x IP or MagicDNS name (port 5900 for Screen Sharing, 9471 for Vamp Sync)."),
            keywords: ["tailscale", "remote", "internet", "wifi", "lan", "ip", "port", "9471", "5900", "magicdns", "vnc"]
        ),
        ControlGuideArticle(
            id: "qr-fingerprint",
            topic: .setup,
            symbol: "qrcode.viewfinder",
            title: String(localized: "Pair Vamp Sync via QR code & verify fingerprints"),
            summary: String(localized: "Tap Add a Mac → Vamp Sync → Scan your Mac’s code to scan Vamp Sync’s QR code from its menu bar. Compare the fingerprint on both screens before clicking Approve on your Mac."),
            keywords: ["qr", "scan", "pair", "fingerprint", "approve", "trust", "security"]
        ),
        ControlGuideArticle(
            id: "touch-gestures",
            topic: .controls,
            symbol: "hand.tap",
            title: String(localized: "Touch & trackpad gestures"),
            summary: String(localized: "Tap to click, double-tap to double-click, two-finger tap to right-click, two-finger drag to scroll. In Vamp Sync, pinch anytime up to 5× and touch-and-hold toggles drag-lock. In built-in Screen Sharing, hold-and-drag drags while pressed, and tap Zoom & Pan in the dock to pinch up to 4×."),
            keywords: ["tap", "click", "right click", "middle click", "scroll", "zoom", "pinch", "drag", "trackpad", "gestures"]
        ),
        ControlGuideArticle(
            id: "displays-apps",
            topic: .controls,
            symbol: "display.2",
            title: String(localized: "Switch displays, single Apps & PiP"),
            summary: String(localized: "Switch between connected Mac monitors from the Displays bar, tap Apps in Vamp Sync to stream one Mac window at a time, or open More → Picture in Picture to float your Mac over other apps."),
            keywords: ["display", "monitor", "multi display", "apps", "window", "pip", "picture in picture", "screenshot", "audio", "mute"]
        ),
        ControlGuideArticle(
            id: "screensharing-controls",
            topic: .controls,
            symbol: "rectangle.and.hand.point.up.left",
            title: String(localized: "Screen Sharing: Direct Touch, Trackpad & Voice"),
            summary: String(localized: "In built-in Screen Sharing sessions, tap the first icon next to End to toggle Direct Touch (tap where you want to click) and Trackpad (slide anywhere to move the cursor). Tap ⌘ for Mac shortcuts, the mic icon for on-device voice dictation, Zoom & Pan to inspect fine details, or ⋯ for Picture in Picture and quality."),
            keywords: ["screen sharing", "vnc", "direct touch", "trackpad", "voice", "dictation", "shortcuts", "dock", "zoom"]
        ),
        ControlGuideArticle(
            id: "terminal-mode",
            topic: .terminal,
            symbol: "terminal",
            title: String(localized: "Terminal Mode & AI coding agents"),
            summary: String(localized: "Turn on Terminal Mode in Vamp Sync’s menu bar, then open More → Tools → Terminal during a session. Switch between Command bar and Raw terminal in ⋯, use the accessory keys (ctrl, esc, tab, ⌃C, arrows), and run agents like Claude, Codex, OpenCode, or Aider inside tmux so sessions survive disconnects."),
            keywords: ["terminal", "shell", "pty", "tmux", "claude", "codex", "opencode", "aider", "gemini", "agent", "raw", "explain"]
        )
    ] + troubleshootingItems
}

private struct ControlGuideArticleCard: View {
    let article: ControlGuideArticle
    let showsTopicTag: Bool

    var body: some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: article.symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ControlDesign.ink)
                .frame(width: 32, height: 32)
                .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if showsTopicTag {
                    ControlMono(text: article.topic.heading, size: 9)
                }
                Text(article.title)
                    .font(.headline)
                    .foregroundStyle(ControlDesign.ink)
                Text(article.summary)
                    .font(.subheadline)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
        .accessibilityElement(children: .combine)
    }
}

/// Fast, dark-glass gesture and toolbar cheat sheet presented inside a live desktop session.
struct ControlSessionControlsSheet: View {
    @Environment(\.isPaper) private var isPaper
    let isViewOnly: Bool
    var isDeckMode: Bool = false
    var onOpenFullGuide: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ControlDesign.section) {
                    VStack(alignment: .leading, spacing: 6) {
                        ControlMono(text: isViewOnly ? "View only session" : (isDeckMode ? "Trackpad deck" : "Desktop session"), size: 10)
                        Text("Session Controls")
                            .font(.system(.title, design: .serif))
                            .foregroundStyle(ControlDesign.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text(isViewOnly
                             ? "This Mac is in View Only mode. Pinch to inspect details and use the bottom bar for picture, audio, and displays."
                             : (isDeckMode
                                ? "Use the lower half as a laptop trackpad while your Mac’s screen stays above the crease."
                                : "Natural touch gestures control your Mac directly, with tools tucked into the bottom bar."))
                            .font(.subheadline)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, ControlDesign.inset)

                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        ControlPrompt(command: "gestures", label: isViewOnly ? "Viewing gestures" : "Touch gestures")
                        VStack(spacing: 0) {
                            if !isViewOnly {
                                ControlGestureRow(symbol: "hand.tap", title: "Tap / Double-tap", detail: "Left-click or double-click.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.point.up.left", title: "Two-finger tap", detail: "Right-click for context menus.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.raised", title: "Three-finger tap", detail: "Middle-click.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.draw", title: "One-finger drag", detail: isDeckMode ? "Move the Mac pointer relatively." : "Move pointer or drag items.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.point.down", title: "Touch and hold", detail: "Toggle drag-lock to drag windows or select text.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "arrow.up.arrow.down", title: "Two-finger drag", detail: "Scroll (or pan the picture when zoomed in).")
                                if !isDeckMode {
                                    ControlRule().padding(.leading, 44)
                                    ControlGestureRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Pinch", detail: "Zoom in up to 5×; pinch back to snap to 1×.")
                                }
                            } else {
                                ControlGestureRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Pinch", detail: "Zoom in up to 5× to read fine detail.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.draw", title: "Two-finger drag", detail: "Pan around the screen while zoomed in.")
                            }
                        }
                        .padding(.horizontal, ControlDesign.inset)
                        .controlGlass()
                    }

                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        ControlPrompt(command: "toolbar", label: "Quick tips")
                        VStack(spacing: 0) {
                            ControlGestureRow(symbol: "chevron.left", title: "Minimize without disconnecting", detail: "Tap Macs to return home while keeping your session running live.")
                            ControlRule().padding(.leading, 44)
                            ControlGestureRow(symbol: "pip.enter", title: "Picture in Picture", detail: "Open More → Picture in Picture (or swipe home with Auto-PiP on) to keep watching your Mac in a floating window.")
                            ControlRule().padding(.leading, 44)
                            ControlGestureRow(symbol: "eye.slash", title: "Hide & restore controls", detail: "Hide the bar from More → Hide controls; tap the small eye in the bottom-right corner to bring it back.")
                            if !isViewOnly {
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "terminal", title: "Terminal & Apps", detail: "Open More → Tools → Terminal for a remote shell, or tap Apps to stream a single window.")
                            }
                        }
                        .padding(.horizontal, ControlDesign.inset)
                        .controlGlass()
                    }

                    if let onOpenFullGuide {
                        Button {
                            dismiss()
                            onOpenFullGuide()
                        } label: {
                            HStack {
                                Label("Open Full Guide & Troubleshooting", systemImage: "book")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle(ControlDesign.ink)
                            .padding(ControlDesign.inset)
                            .controlGlass(interactive: true)
                        }
                        .buttonStyle(ControlPressStyle())
                    }
                }
                .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
            }
            .background { ControlBackground() }
            .navigationBarTitleDisplayMode(.inline)
            #if SCREENSHOTS
            .modifier(DisableDuoVerticalBarModifier())
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(isPaper ? .light : .dark)
        .tint(ControlDesign.accent)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

/// Compact one-time tip pill shown on the user's first desktop session.
struct ControlSessionQuickTipBanner: View {
    let isViewOnly: Bool
    let onOpenControls: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: ControlDesign.stack) {
            Image(systemName: isViewOnly ? "eye" : "hand.tap")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ControlDesign.chrome.opacity(0.9))
                .accessibilityHidden(true)

            Text(isViewOnly
                 ? "Pinch to zoom · Two-finger drag to pan"
                 : "Tap click · 2-finger right-click/scroll · Pinch zoom")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Controls", action: onOpenControls)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ControlDesign.chromeInverse)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(ControlDesign.chrome, in: Capsule())
                .contentShape(Rectangle().inset(by: -6))
                .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.72))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss gesture tip")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: 420)
        .background(ControlDesign.chromeGround(0.76), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ControlDesign.chrome.opacity(0.16), lineWidth: 0.8)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Side-by-side plain-English guide comparing Built-in macOS Screen Sharing and Vamp Sync.
/// Used both in the full Guide and as an expandable helper inside Add a Mac.
struct ControlConnectionComparisonCard: View {
    var selectedSource: ControlMacSource? = nil
    var onSelectSync: (() -> Void)? = nil
    var onSelectScreenSharing: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            modeBlock(
                symbol: "display",
                badge: selectedSource == .screenSharing ? "Selected" : "Fastest start",
                title: "macOS Screen Sharing",
                points: [
                    "Nothing to install on your Mac — turn it on in macOS System Settings.",
                    "Sign in with your Mac short username & password over Wi-Fi, Tailscale, or SSH.",
                    "Works at the Lock Screen with Direct Touch, Trackpad, Mac shortcuts, Voice & PiP."
                ],
                buttonTitle: (onSelectScreenSharing != nil && selectedSource != .screenSharing) ? "Choose Screen Sharing" : nil,
                action: onSelectScreenSharing
            )

            ControlRule()

            modeBlock(
                symbol: "macwindow.on.rectangle",
                badge: selectedSource == .sync ? "Selected" : "Best quality",
                title: "Vamp Sync",
                points: [
                    "Hardware H.264/HEVC video, Mac audio streaming, and HDR support.",
                    "Stream single Mac app windows, switch multi-display thumbnails, and use Terminal Mode.",
                    "Pair once with a QR code — no Mac password needed after approval."
                ],
                buttonTitle: (onSelectSync != nil && selectedSource != .sync) ? "Choose Vamp Sync" : nil,
                action: onSelectSync
            )
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
    }

    private func modeBlock(
        symbol: String,
        badge: LocalizedStringKey,
        title: LocalizedStringKey,
        points: [LocalizedStringKey],
        buttonTitle: LocalizedStringKey?,
        action: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            HStack(spacing: ControlDesign.gap) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ControlDesign.ink)
                    .frame(width: 28, height: 28)
                    .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                ControlMono(text: badge, size: 8.5, color: ControlDesign.endInk)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(ControlDesign.endFill, in: Capsule())
                    .fixedSize()
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                    HStack(alignment: .top, spacing: 6) {
                        Text(verbatim: "•")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(ControlDesign.secondary)
                            .accessibilityHidden(true)
                        Text(point)
                            .font(.footnote)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.leading, 36)

            if let buttonTitle, let action {
                Button {
                    AppHaptics.selection()
                    action()
                } label: {
                    ControlCapsule(title: buttonTitle, symbol: "arrow.right")
                }
                .buttonStyle(ControlPressStyle())
                .padding(.leading, 36)
                .padding(.top, 2)
            }
        }
    }
}

/// Compact one-time tip pill shown on the user's first built-in Screen Sharing session.
struct ScreenSharingQuickTipBanner: View {
    let isTrackpadMode: Bool
    var isViewOnly: Bool = false
    let onOpenControls: () -> Void
    let onDismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tipSymbol: String {
        if isViewOnly { return "eye" }
        return isTrackpadMode ? "rectangle.and.hand.point.up.left" : "hand.tap"
    }

    private var tipText: LocalizedStringKey {
        if isViewOnly {
            return "View Only · Tap Zoom & Pan to inspect · Tap VIEW ONLY at top to control"
        }
        return isTrackpadMode
            ? "Slide anywhere to move cursor · Tap to click · ⌘ for shortcuts"
            : "Tap to click · Tap the hand icon for Trackpad · Mic dictates"
    }

    var body: some View {
        HStack(spacing: ControlDesign.stack) {
            Image(systemName: tipSymbol)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ControlDesign.chrome.opacity(0.92))
                .accessibilityHidden(true)

            Text(tipText)
                .font(.caption.weight(.medium))
                .foregroundStyle(ControlDesign.chrome.opacity(0.94))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Controls", action: onOpenControls)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ControlDesign.chromeInverse)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(ControlDesign.chrome, in: Capsule())
                .contentShape(Rectangle().inset(by: -5))
                .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(ControlDesign.chrome.opacity(0.8))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle().inset(by: -5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss Screen Sharing tip")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: 440)
        .background(ControlDesign.chromeGround(0.82), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(ControlDesign.chrome.opacity(0.18), lineWidth: 0.8)
        }
        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
    }
}

/// Fast dark-glass dock & gesture cheat sheet for built-in macOS Screen Sharing sessions.
struct ScreenSharingControlsSheet: View {
    @Environment(\.isPaper) private var isPaper
    let isTrackpadMode: Bool
    let isViewOnly: Bool
    var onOpenFullGuide: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ControlDesign.section) {
                    VStack(alignment: .leading, spacing: 6) {
                        ControlMono(text: isViewOnly ? "Screen Sharing · View only" : (isTrackpadMode ? "Screen Sharing · Trackpad" : "Screen Sharing · Direct Touch"), size: 10)
                        Text("Screen Sharing Controls")
                            .font(.system(.title, design: .serif))
                            .foregroundStyle(ControlDesign.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text(isViewOnly
                             ? "View Only is active — remote clicks and typing are paused. Tap VIEW ONLY at the top (or ⋯ → Enable Control) anytime to resume control."
                             : "Every button in the bottom dock explained — switch between Direct Touch and Trackpad anytime.")
                            .font(.subheadline)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, ControlDesign.inset)

                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        ControlPrompt(command: "dock", label: "Bottom dock buttons")
                        VStack(spacing: 0) {
                            ControlGestureRow(symbol: "chevron.left", title: "End", detail: "Disconnects the Screen Sharing session and returns to your Macs list.")
                            if !isViewOnly {
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: isTrackpadMode ? "rectangle.and.hand.point.up.left" : "hand.tap", title: "Direct Touch / Trackpad", detail: "Direct Touch clicks directly where you tap. Trackpad lets you slide anywhere to move the Mac cursor smoothly.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "keyboard", title: "Keyboard", detail: "Compose text and tap Send, or tap modifier (⌘ ⌥ ⌃ ⇧) and special keys directly.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "command", title: "Mac Shortcuts", detail: "One-tap chips for Mission Control, Spotlight, Switch Apps, Copy, Paste, Undo, Esc, and Lock Mac.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "mic", title: "Voice Dictation", detail: "Transcribes speech on-device into your Mac. Tap Send to type or ✕ to cancel.")
                            }
                            ControlRule().padding(.leading, 44)
                            ControlGestureRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Zoom & Pan", detail: "Pauses remote clicks so you can pinch-zoom up to 4× and drag around fine UI details. Tap Done when finished.")
                            ControlRule().padding(.leading, 44)
                            ControlGestureRow(symbol: "ellipsis.circle", title: "More options", detail: "Send Clipboard, Refresh Screen, Quality (Fastest / Balanced / Data Saver), Fit vs Fill, Picture in Picture, View Only, Stats, and Hide Toolbar (tap the bottom-right eye icon to bring it back).")
                        }
                        .padding(.horizontal, ControlDesign.inset)
                        .controlGlass()
                    }

                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        ControlPrompt(command: "gestures", label: isViewOnly ? "Viewing gestures" : (isTrackpadMode ? "Trackpad gestures" : "Direct Touch gestures"))
                        VStack(spacing: 0) {
                            if isViewOnly {
                                ControlGestureRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Zoom & Pan mode", detail: "Tap the Zoom & Pan button in the dock, then pinch up to 4× and drag to inspect details.")
                            } else if isTrackpadMode {
                                ControlGestureRow(symbol: "hand.draw", title: "One-finger slide", detail: "Move the Mac pointer relatively from its current position.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.tap", title: "Tap / Double-tap", detail: "Left-click or double-click wherever the Mac pointer is.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.point.up.left", title: "Two-finger tap", detail: "Right-click at the Mac pointer.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "arrow.up.arrow.down", title: "Two-finger drag", detail: "Scroll windows vertically or horizontally.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.point.down", title: "Press, hold & slide", detail: "Click-and-drag windows or select text; releasing lifts the click.")
                            } else {
                                ControlGestureRow(symbol: "hand.tap", title: "Tap / Double-tap", detail: "Left-click or double-click right where you tap.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.point.up.left", title: "Two-finger tap", detail: "Right-click to open context menus.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "arrow.up.arrow.down", title: "Two-finger drag", detail: "Scroll windows smoothly.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "hand.point.down", title: "Press, hold & drag", detail: "Click-and-drag to move windows or select text; releasing lifts the click.")
                                ControlRule().padding(.leading, 44)
                                ControlGestureRow(symbol: "arrow.up.left.and.arrow.down.right", title: "Pinch & pan (via Zoom & Pan)", detail: "Tap Zoom & Pan in the dock, then pinch up to 4× and drag with one finger to pan.")
                            }
                        }
                        .padding(.horizontal, ControlDesign.inset)
                        .controlGlass()
                    }

                    if let onOpenFullGuide {
                        Button {
                            dismiss()
                            onOpenFullGuide()
                        } label: {
                            HStack {
                                Label("Open Full Guide & Troubleshooting", systemImage: "book")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle(ControlDesign.ink)
                            .padding(ControlDesign.inset)
                            .controlGlass(interactive: true)
                        }
                        .buttonStyle(ControlPressStyle())
                    }
                }
                .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
            }
            .background { ControlBackground() }
            .navigationBarTitleDisplayMode(.inline)
            #if SCREENSHOTS
            .modifier(DisableDuoVerticalBarModifier())
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(isPaper ? .light : .dark)
        .tint(ControlDesign.accent)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

#Preview("Control Guide · Dark") {
    ControlGuideView(initialTopic: .controls, onAddMac: {}, onReplayWalkthrough: {})
        .preferredColorScheme(.dark)
}

#Preview("Session Controls Sheet") {
    ControlSessionControlsSheet(isViewOnly: false, onOpenFullGuide: {})
}
