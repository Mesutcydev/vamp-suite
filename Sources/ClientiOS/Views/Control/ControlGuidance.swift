import SwiftUI
import SharedModels

/// Persistent flags for Vamp Control's onboarding, setup checklist, and contextual tips.
enum ControlGuidanceKeys {
    static let onboardingCompleted = "control.guidance.onboardingCompleted"
    static let checklistDismissed = "control.guidance.checklistDismissed"
    static let sessionTipSeen = "control.guidance.sessionTipSeen"
    static let terminalTipSeen = "control.guidance.terminalTipSeen"
    static let syncInstalled = "control.promo.syncInstalled"

    static func resetTips() {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: checklistDismissed)
        defaults.set(false, forKey: sessionTipSeen)
        defaults.set(false, forKey: terminalTipSeen)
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
                .frame(maxWidth: ControlDesign.maxWidth, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background { ControlBackground() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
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
                .font(.system(size: 30, weight: .regular, design: .serif))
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
            TextField("Search gestures, Tailscale, unlock, Terminal…", text: $query)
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
                        withAnimation(.snappy(duration: 0.2)) {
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
                        .frame(minHeight: ControlDesign.buttonHeight - 4)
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
                    Text("Try searching for \"Tailscale\", \"right-click\", \"scroll\", \"Terminal\", \"Wake\", or \"View Only\".")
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
                ControlPrompt(command: "setup", label: "Four steps to connect")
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
                    ControlGestureRow(symbol: "chevron.left", title: "Macs", detail: "Returns to Home while keeping the session live. Tap the live preview card to jump back in, or End to disconnect.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "keyboard", title: "Keyboard", detail: "Type with the iOS keyboard, sticky ⌘ ⌥ ⌃ ⇧ modifiers, and Mac shortcuts.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "display.2", title: "Displays", detail: "Switch between connected Mac monitors, or Show all displays to jump via live thumbnails.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "macwindow", title: "Apps", detail: "Switch from the full desktop to streaming a single Mac app window on the same session.")
                    ControlRule().padding(.leading, 44)
                    ControlGestureRow(symbol: "ellipsis", title: "More menu", detail: "Picture sizing (Fit / Fill / Reset zoom / PiP / Screenshot), Tools (Terminal, Annotate, Clipboard), Bluetooth mouse & keyboard, audio mute, stats, and Hide controls.")
                }
                .padding(.horizontal, ControlDesign.inset)
                .controlGlass()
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
            title: "Mac doesn’t appear nearby",
            summary: "Make sure Vamp Sync is open in your Mac’s menu bar and both devices are on the same Wi-Fi. Check that iOS Settings → Vamp Control → Local Network is enabled. On a different network, connect Tailscale on both devices and add your Mac by QR code or its 100.x IP.",
            keywords: ["wifi", "lan", "bonjour", "discover", "nearby", "missing", "offline", "local network", "tailscale"]
        ),
        ControlGuideArticle(
            id: "view-only",
            topic: .troubleshooting,
            symbol: "eye",
            title: "Can see my Mac, but can’t click or type",
            summary: "Check three things: (1) View only in Settings isn’t turned on; (2) your Mac is running the free website edition of Vamp Sync (the Mac App Store edition is View Only by sandbox policy); and (3) Accessibility permission is enabled for Vamp Sync in macOS System Settings.",
            keywords: ["view only", "accessibility", "click", "type", "input", "app store", "sandbox", "keyboard", "mouse"]
        ),
        ControlGuideArticle(
            id: "remote-unlock",
            topic: .troubleshooting,
            symbol: "lock.open",
            title: "Mac is locked (Remote Unlock)",
            summary: "When your Mac shows the lock screen, enter your Mac login password in the prompt to unlock remotely (available on full-control hosts that enable it). On View Only hosts, unlock directly on your Mac and tap Refresh.",
            keywords: ["lock", "unlock", "password", "login", "screen"]
        ),
        ControlGuideArticle(
            id: "wake-mac",
            topic: .troubleshooting,
            symbol: "sun.max",
            title: "Waking a sleeping Mac (Wake-on-LAN)",
            summary: "Long-press an offline local Mac on Home and choose Wake Mac. Wake-on-LAN works over local networks (most reliably on Ethernet). For Wi-Fi Macs that sleep deeply, turn on Keep Mac Awake in Vamp Sync.",
            keywords: ["wake", "wol", "sleep", "offline", "ethernet", "wifi", "awake"]
        ),
        ControlGuideArticle(
            id: "performance",
            topic: .troubleshooting,
            symbol: "gauge.with.dots.needle.67percent",
            title: "Lag, blurriness, or battery usage",
            summary: "Open Settings → Sync streaming and choose Balanced or Eco quality, or turn on Low power mode. Enable Stats overlay to inspect live FPS, latency, and bandwidth during a session.",
            keywords: ["lag", "slow", "fps", "latency", "quality", "eco", "balanced", "sharp", "full", "battery", "low power", "stats"]
        ),
        ControlGuideArticle(
            id: "controls-hidden",
            topic: .troubleshooting,
            symbol: "eye.slash",
            title: "Bring back hidden session controls",
            summary: "If you chose Hide controls from the More menu, tap the small semi-transparent eye button in the bottom-right corner of the stream to reveal the bar again.",
            keywords: ["hide", "controls", "bar", "eye", "missing", "menu", "disconnect"]
        ),
        ControlGuideArticle(
            id: "app-lock",
            topic: .troubleshooting,
            symbol: "faceid",
            title: "App Lock & privacy cover",
            summary: "Enable App Lock in Settings to require Face ID or your passcode before opening Vamp Control. While enabled, Vamp also hides your Mac’s live screen from the iOS app switcher snapshot.",
            keywords: ["face id", "passcode", "lock", "privacy", "security", "switcher"]
        )
    ]

    static let all: [ControlGuideArticle] = [
        ControlGuideArticle(
            id: "install-sync",
            topic: .setup,
            symbol: "arrow.down.app",
            title: "Install Vamp Sync & macOS permissions",
            summary: "Install Vamp Sync on your Mac and grant Screen Recording (required) plus Accessibility (website edition, for pointer and keyboard control). The Mac App Store edition is View Only.",
            keywords: ["install", "sync", "permissions", "screen recording", "accessibility", "setup", "editions"]
        ),
        ControlGuideArticle(
            id: "tailscale-lan",
            topic: .setup,
            symbol: "network",
            title: "Local Wi-Fi vs. Tailscale",
            summary: "Same Wi-Fi discovers Macs automatically. For remote access from anywhere without port forwarding or cloud relays, install Tailscale on both devices and connect using your Mac’s 100.x IP or MagicDNS name (port 9471).",
            keywords: ["tailscale", "remote", "internet", "wifi", "lan", "ip", "port", "9471", "magicdns"]
        ),
        ControlGuideArticle(
            id: "qr-fingerprint",
            topic: .setup,
            symbol: "qrcode.viewfinder",
            title: "Pair via QR code & verify fingerprints",
            summary: "Tap Add a Mac → Scan your Mac’s code to scan Vamp Sync’s QR code from its menu bar. Compare the fingerprint on both screens before clicking Approve on your Mac.",
            keywords: ["qr", "scan", "pair", "fingerprint", "approve", "trust", "security"]
        ),
        ControlGuideArticle(
            id: "touch-gestures",
            topic: .controls,
            symbol: "hand.tap",
            title: "Touch & trackpad gestures",
            summary: "Tap to click, double-tap to double-click, two-finger tap to right-click, three-finger tap to middle-click, one-finger drag to move, touch-and-hold for drag-lock, two-finger drag to scroll (or pan when zoomed), and pinch to zoom up to 5×.",
            keywords: ["tap", "click", "right click", "middle click", "scroll", "zoom", "pinch", "drag", "trackpad", "gestures"]
        ),
        ControlGuideArticle(
            id: "displays-apps",
            topic: .controls,
            symbol: "display.2",
            title: "Switch displays, single Apps & PiP",
            summary: "Use Displays in the session bar to switch monitors or view all displays at once. Tap Apps to stream one Mac window at a time, or open More → Picture for Fit/Fill, Screenshot, and Picture in Picture.",
            keywords: ["display", "monitor", "multi display", "apps", "window", "pip", "picture in picture", "screenshot", "audio", "mute"]
        ),
        ControlGuideArticle(
            id: "terminal-mode",
            topic: .terminal,
            symbol: "terminal",
            title: "Terminal Mode & AI coding agents",
            summary: "Turn on Terminal Mode in Vamp Sync’s menu bar, then open More → Tools → Terminal during a session. Switch between Command bar and Raw terminal in ⋯, use the accessory keys (ctrl, esc, tab, ⌃C, arrows), and run agents like Claude, Codex, OpenCode, or Aider inside tmux so sessions survive disconnects.",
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
                            .font(.system(size: 28, weight: .regular, design: .serif))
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
                .frame(maxWidth: ControlDesign.maxWidth, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, ControlDesign.gap)
                .padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
            }
            .background { ControlBackground() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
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
                .foregroundStyle(.white.opacity(0.9))
                .accessibilityHidden(true)

            Text(isViewOnly
                 ? "Pinch to zoom · Two-finger drag to pan"
                 : "Tap click · 2-finger right-click/scroll · Pinch zoom")
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Controls", action: onOpenControls)
                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.black)
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .background(Color.white, in: Capsule())
                .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss gesture tip")
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(maxWidth: 420)
        .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

#Preview("Control Guide · Dark") {
    ControlGuideView(initialTopic: .controls, onAddMac: {}, onReplayWalkthrough: {})
        .preferredColorScheme(.dark)
}

#Preview("Session Controls Sheet") {
    ControlSessionControlsSheet(isViewOnly: false, onOpenFullGuide: {})
}
