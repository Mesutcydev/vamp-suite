import SwiftUI
import AppKit
import Discovery
import ScreenSharingRFB
import SharedModels

/// Home of Vamp Control for macOS. Toolbar tabs switch between your Macs, Vamp
/// Assistant and trusted Macs; the Macs tab shows a grid of cards, the Vamp Sync
/// promo card and the add-by-address bar, or the discovery radar while nothing
/// has been found yet.
struct MacHostsScreen: View {
    enum Tab: Hashable { case macs, assistant, trusted }

    @ObservedObject var environment: ClientAppEnvironment
    @ObservedObject var assistant: MacAssistantSession
    @ObservedObject var screenSharing: MacScreenSharingSessionModel
    @ObservedObject private var screenSharingLibrary: ScreenSharingLibraryViewModel
    @ObservedObject private var hostsVM: HostsListViewModel
    @ObservedObject private var coordinator: ClientSessionCoordinator
    @StateObject private var trustedVM: ClientTrustedHostsViewModel
    @Environment(\.openWindow) private var openWindow

    @State private var tab: Tab = .macs
    /// Store screenshots launch with `-VampSampleHosts YES`: the real interface with fictional Macs,
    /// so nobody's network names or trusted devices end up in public images. Read from the launch
    /// arguments only; nothing is saved and every other behaviour is unchanged.
    private static let usesSampleHosts = UserDefaults.standard.bool(forKey: "VampSampleHosts")
    private var displayHosts: [DiscoveredHostRow] { Self.usesSampleHosts ? MacSampleHosts.rows : hostsVM.displayHosts }
    @AppStorage(MacExperiments.assistantKey) private var assistantEnabled = false
    @State private var manualAddress: String = ""
    @State private var manualAddError: String?
    /// Tracks an in-flight async Tailscale DNS resolution so Connect can't be double-clicked.
    @State private var resolvingHostID: DiscoveredHostRow.ID?

    /// The host currently being woken (drives its button spinner), plus a
    /// transient toast describing what the wake attempt actually dispatched.
    @State private var wakingHostID: DiscoveredHostRow.ID?
    @State private var wakeFeedback: String?
    @State private var wakeFeedbackIsError = false

    /// Set when the user taps Connect on a Tailscale/relay host while the VPN is
    /// off; drives a warning alert so we don't fire a doomed long-timeout connect
    /// to an address that can't resolve without Tailscale up.
    @State private var pendingTailscaleHost: DiscoveredHostRow?
    @State private var showsAssistantPairing = false
    @State private var showsScreenSharingSheet = false
    @State private var prefilledScreenSharingAddress = ""
    @State private var editingScreenSharingHost: SavedScreenSharingHost?
    @State private var confirmForgetAssistant = false

    @ObservedObject private var nicknames = MacHostNicknameStore.shared
    /// The host being renamed, plus the in-progress text.
    @State private var renamingHost: DiscoveredHostRow?
    @State private var renameText = ""

    /// The manual-add field is the only text control on the screen, so AppKit
    /// made it first responder on launch — a blue focus ring shouting for
    /// attention before the user has any intent to type an address.
    @FocusState private var manualFieldFocused: Bool

    /// The shell's daily-limit gate. When it refuses, the shell presents Vamp Pro instead of connecting.
    private let allowsNewSession: () -> Bool
    private let onSessionBlocked: () -> Void

    init(environment: ClientAppEnvironment, assistant: MacAssistantSession,
         screenSharing: MacScreenSharingSessionModel,
         allowsNewSession: @escaping () -> Bool = { true },
         onSessionBlocked: @escaping () -> Void = {}) {
        self.environment = environment
        self.assistant = assistant
        self.screenSharing = screenSharing
        self._screenSharingLibrary = ObservedObject(wrappedValue: screenSharing.library)
        self.hostsVM = environment.sharedHostsViewModel
        self.coordinator = environment.sessionCoordinator
        _trustedVM = StateObject(wrappedValue: ClientTrustedHostsViewModel(peerStore: environment.trustedPeerStore))
        self.allowsNewSession = allowsNewSession
        self.onSessionBlocked = onSessionBlocked
    }

    var body: some View {
        Group {
            switch tab {
            case .macs: macsTab
            case .assistant:
                // Falls back to Macs if the experimental switch is turned off while this tab is open.
                if assistantEnabled { assistantTab } else { macsTab }
            case .trusted: trustedTab
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MacBrand.pageBackdrop)
        .defaultFocus($manualFieldFocused, false)
        .toolbar {
            wordmarkItem
            tabsItem
            statusItem
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsScreenSharingSheet = true
                } label: {
                    Label("Screen Sharing", systemImage: "display")
                }
                .help("Connect directly to macOS Screen Sharing (no Mac app needed)")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    screenSharingLibrary.refresh()
                    Task { await hostsVM.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isScanning)
                .help("Search the local network again")
            }
            ToolbarItem(placement: .primaryAction) { settingsButton }
        }
        .task {
            screenSharingLibrary.start()
            await hostsVM.start()
        }
        .task { await trustedVM.refresh() }
        #if SCREENSHOTS
        .onAppear { MacHostThumbnails.shared.seedSamples(for: displayHosts.map(\.id)) }
        #endif
        .overlay {
            if isConnecting {
                connectingOverlay
            }
        }
        .overlay(alignment: .bottom) {
            if let wakeFeedback {
                wakeToast(wakeFeedback, isError: wakeFeedbackIsError)
                    .padding(.bottom, 76)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Warn before connecting to a Tailscale/relay host with the VPN off —
        // otherwise the connect attempt just hangs until a long timeout because
        // the ts.net / 100.x address can't resolve without Tailscale running.
        .alert("Turn on Tailscale", isPresented: Binding(
            get: { pendingTailscaleHost != nil },
            set: { if !$0 { pendingTailscaleHost = nil } }
        )) {
            Button("Open Tailscale") {
                openTailscaleApp()
                pendingTailscaleHost = nil
            }
            Button("Connect anyway") {
                let host = pendingTailscaleHost
                pendingTailscaleHost = nil
                if let host { startConnect(to: host) }
            }
            Button("Cancel", role: .cancel) { pendingTailscaleHost = nil }
        } message: {
            Text("This looks like a Tailscale address. Make sure the Tailscale VPN is connected on this Mac, then try again — otherwise the host can’t be reached.")
        }
        .sheet(isPresented: $showsAssistantPairing) {
            MacAssistantPairingSheet(model: assistant)
        }
        .sheet(isPresented: $showsScreenSharingSheet, onDismiss: {
            prefilledScreenSharingAddress = ""
            editingScreenSharingHost = nil
        }) {
            MacScreenSharingConnectSheet(
                model: screenSharing,
                initialAddress: prefilledScreenSharingAddress,
                editingHost: editingScreenSharingHost,
                allowsNewSession: allowsNewSession,
                onSessionBlocked: onSessionBlocked
            )
        }
        .confirmationDialog("Forget the saved Assistant?", isPresented: $confirmForgetAssistant, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { assistant.disconnect(forget: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll need to pair this Mac again to use the Assistant.")
        }
        .sheet(item: $renamingHost) { row in
            MacRenameHostSheet(
                advertisedName: row.endpoint.metadata.displayName,
                text: $renameText,
                onCancel: { renamingHost = nil },
                onSave: {
                    nicknames.setNickname(renameText, for: row.endpoint)
                    renamingHost = nil
                }
            )
        }
    }

    private var isConnecting: Bool {
        switch coordinator.phase {
        case .connecting, .signalingConnected, .negotiating:
            return true
        default:
            return false
        }
    }

    private var isScanning: Bool { hostsVM.state == .loading }

    private var isTailscaleActive: Bool { coordinator.tailscaleVPNStatus == .active }

    // MARK: - Toolbar

    /// Leading and unchromed: a wordmark, not a control.
    @ToolbarContentBuilder
    private var wordmarkItem: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { MacBrandWordmark() }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) { MacBrandWordmark() }
        }
    }

    /// The tabs draw their own glass capsule, so macOS 26's automatic one is hidden.
    @ToolbarContentBuilder
    private var tabsItem: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .principal) { homeTabs }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .principal) { homeTabs }
        }
    }

    private var totalMacCount: Int {
        displayHosts.count + (Self.usesSampleHosts ? 0 : screenSharingLibrary.savedHosts.count + screenSharingLibrary.unsavedNearbyHosts.count)
    }

    private var homeTabs: some View {
        MacHomeTabs(selection: $tab,
                    showsAssistant: assistantEnabled,
                    macCount: totalMacCount,
                    assistantIsSaved: assistant.savedAddress != nil,
                    trustedCount: Self.usesSampleHosts ? MacSampleHosts.peers.count + MacSampleHosts.signIns.count
                        : trustedVM.trustedHosts.count + screenSharingLibrary.savedHosts.count)
    }

    /// Ambient status, not a control: no automatic glass behind it.
    @ToolbarContentBuilder
    private var statusItem: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .primaryAction) { discoveryStatus }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .primaryAction) { discoveryStatus }
        }
    }

    private var discoveryStatus: some View {
        MacStatusPill(title: discoveryStatusText, tone: discoveryTone, isWorking: isScanning)
            .accessibilityLabel("Discovery status")
            .accessibilityValue(discoveryStatusText)
    }

    @ViewBuilder
    private var settingsButton: some View {
        if #available(macOS 14.0, *) {
            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Settings (⌘,)")
        } else {
            Button {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Settings (⌘,)")
        }
    }

    private var discoveryTone: MacStatusTone {
        if case .localNetworkIssue = hostsVM.state { return .attention }
        let hasScreenSharing = !Self.usesSampleHosts && (!screenSharingLibrary.savedHosts.isEmpty || !screenSharingLibrary.unsavedNearbyHosts.isEmpty)
        return (displayHosts.contains(where: \.isAvailable) || hasScreenSharing) ? .live : .idle
    }

    /// One line, one fact: "2 of 2 online" says both counts at once.
    private var discoveryStatusText: String {
        if case .localNetworkIssue = hostsVM.state { return "Network blocked" }
        let syncTotal = displayHosts.count
        let syncOnline = displayHosts.filter(\.isAvailable).count
        let vncSaved = Self.usesSampleHosts ? [] : screenSharingLibrary.savedHosts
        let vncNearby = Self.usesSampleHosts ? [] : screenSharingLibrary.unsavedNearbyHosts
        let vncOnline = vncSaved.filter { isScreenSharingReachable($0) }.count + vncNearby.count
        let total = syncTotal + vncSaved.count + vncNearby.count
        let online = syncOnline + vncOnline
        guard total > 0 else { return isScanning ? "Scanning" : "No Macs" }
        if online == total {
            return "\(online) online"
        }
        return "\(online) of \(total) online"
    }

    // MARK: - Macs tab

    private var macsTab: some View {
        VStack(spacing: 0) {
            macsContent
            manualEntryBar
        }
    }

    @ViewBuilder
    private var macsContent: some View {
        if case .localNetworkIssue(let message) = hostsVM.state {
            discoveryView(issue: message)
        } else if totalMacCount > 0 {
            hostsGrid
        } else {
            discoveryView(issue: nil)
        }
    }

    private var networkMeta: String {
        isTailscaleActive ? "Local network · Tailscale" : "Local network"
    }

    private func pageHeader(meta: String, title: String, lede: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            MacMetaLabel(text: meta)
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .tracking(-0.6)
                .accessibilityAddTraits(.isHeader)
            Text(lede)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func isScreenSharingReachable(_ saved: SavedScreenSharingHost) -> Bool {
        screenSharingLibrary.isReachableLocally(saved)
            || (saved.isTailscale && isTailscaleActive)
            || saved.isLoopbackTunnel
            || saved.usesSSHTunnel
    }

    /// At most one reachable card across Sync + Screen Sharing gets the crimson `.primary` button.
    private var primaryConnectCardID: String? {
        if let firstSync = displayHosts.first(where: \.isAvailable) {
            return "sync:\(firstSync.id.uuidString)"
        }
        if !Self.usesSampleHosts,
           let firstRFB = screenSharingLibrary.savedHosts.first(where: { isScreenSharingReachable($0) }) {
            return "rfb:\(firstRFB.id.uuidString)"
        }
        return nil
    }

    private var hostsGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pageHeader(meta: networkMeta,
                           title: "Your Macs",
                           lede: MacDistributionPolicy.isAppStoreEdition
                               ? "Pick a Mac to connect via Vamp Sync or built-in macOS Screen Sharing."
                               : "Pick a Mac to see and control it — via Vamp Sync or built-in macOS Screen Sharing (no Mac app needed).")

                if let message = errorBannerMessage {
                    noticeBanner(message)
                }

                let primaryID = primaryConnectCardID
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 232, maximum: 380), spacing: 18, alignment: .top)],
                          alignment: .leading, spacing: 18) {
                    ForEach(displayHosts) { row in
                        MacHostCard(
                            row: row,
                            displayName: nicknames.displayName(for: row.endpoint),
                            isRenamed: nicknames.nickname(for: row.endpoint) != nil,
                            isBusy: isConnecting || resolvingHostID == row.id,
                            canWake: canWake(row),
                            isWaking: wakingHostID == row.id,
                            isPrimary: primaryID == "sync:\(row.id.uuidString)",
                            onConnect: { connect(to: row) },
                            onWake: { sendWake(row) },
                            onRename: { beginRename(row) },
                            onResetName: { nicknames.setNickname(nil, for: row.endpoint) },
                            onToggleSave: {
                                if row.isSaved { hostsVM.removeSavedHost(row.id) }
                                else { hostsVM.saveHost(row.id) }
                            },
                            onOpenInNewWindow: {
                                openWindow(value: MacSessionWindowTarget(
                                    hostID: row.endpoint.metadata.hostID,
                                    hostName: nicknames.displayName(for: row.endpoint),
                                    kind: .syncSession,
                                    instanceID: UUID()
                                ))
                            }
                        )
                    }

                    if !Self.usesSampleHosts {
                        ForEach(screenSharingLibrary.savedHosts) { saved in
                            macScreenSharingCard(saved: saved, isPrimary: primaryID == "rfb:\(saved.id.uuidString)")
                        }
                        ForEach(screenSharingLibrary.unsavedNearbyHosts) { nearby in
                            macNearbyScreenSharingCard(nearby: nearby)
                        }
                    }
                }

                if !MacDistributionPolicy.isAppStoreEdition {
                    MacSyncPromoCard(wide: true)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: 1100, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 18)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity)
        }
    }

    private func noticeBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            MacStatusDot(tone: .attention)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .macCard(radius: 12)
    }

    // MARK: - Discovery (nothing found yet, scanning, or blocked)

    private func discoveryView(issue: String?) -> some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 14) {
                    DiscoveryRadar(isScanning: isScanning && issue == nil, isBlocked: issue != nil)
                        .padding(.bottom, 4)
                    Text(issue != nil ? "Local network unavailable" : (isScanning ? "Looking for your Macs" : "No Macs found yet"))
                        .font(.system(size: 24, weight: .bold))
                        .tracking(-0.4)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text(issue ?? "Turn on built-in macOS Screen Sharing (no app needed) or open Vamp Sync on the Mac you want to reach.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 440)
                    discoveryChecklist(blocked: issue != nil)
                    if !MacDistributionPolicy.isAppStoreEdition {
                        MacSyncPromoCard(wide: true)
                            .frame(maxWidth: 640)
                            .padding(.top, 6)
                    }
                    Link("Why can’t I see my Mac?", destination: VampProductLinks.support)
                        .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                }
                .padding(32)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
    }

    private func discoveryChecklist(blocked: Bool) -> some View {
        VStack(spacing: 0) {
            DiscoveryChecklistRow(
                mark: blocked ? .blocked : (isScanning ? .working : .idle),
                title: "Local network",
                detail: blocked ? "Allow Local Network for Vamp Control in System Settings"
                    : (isScanning ? "Searching with Bonjour on Wi-Fi and Ethernet" : "No Vamp Sync answered yet")
            ) {
                if isScanning && !blocked {
                    MacMetaLabel(text: "Searching")
                } else {
                    Button("Search again") { Task { await hostsVM.refresh() } }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                        .disabled(isScanning)
                }
            }
            Divider().opacity(0.5)
            DiscoveryChecklistRow(
                mark: isTailscaleActive ? .done : .idle,
                title: "Tailscale",
                detail: isTailscaleActive ? "Connected on this Mac" : "Off · only needed for Macs away from this network"
            ) {
                if isTailscaleActive {
                    MacMetaLabel(text: "Ready")
                } else {
                    Button("Open Tailscale", action: openTailscaleApp)
                        .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                }
            }
            Divider().opacity(0.5)
            DiscoveryChecklistRow(mark: .add, title: "Built-in Screen Sharing", detail: "Connect with no Mac app — turn on Sharing → Screen Sharing") {
                Button("Screen Sharing…") { showsScreenSharingSheet = true }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
            }
            Divider().opacity(0.5)
            DiscoveryChecklistRow(mark: .add, title: "By address", detail: "Type an IP address, .local, Tailscale, or vnc:// address below") {
                Button("Add Mac…") { manualFieldFocused = true }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
            }
        }
        .padding(.horizontal, 4)
        .frame(maxWidth: 460)
        .macCard(radius: 16)
    }

    // MARK: - Assistant tab

    private var assistantTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pageHeader(meta: "Vamp Assistant · private port 9575",
                           title: "Assistant",
                           lede: "Reach a Mac running Vamp Assistant over your LAN or Tailscale. It pairs with a code instead of discovery.")
                assistantCard
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
    }

    private var assistantCard: some View {
        HStack(spacing: 14) {
            MacMarkTile(size: 46, arc: .control, badge: "sparkles")

            VStack(alignment: .leading, spacing: 3) {
                Text("Desktop via Vamp Assistant")
                    .font(.system(size: 14, weight: .semibold))
                Text(assistant.savedAddress ?? "Not paired yet")
                    .font(MacBrand.mono(12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let error = assistant.errorMessage {
                    HStack(alignment: .top, spacing: 6) {
                        MacStatusDot(tone: .attention)
                        Text(error)
                            .font(.caption)
                            .lineLimit(2)
                    }
                }
            }

            Spacer(minLength: 12)

            if assistant.isWorking {
                ProgressView().controlSize(.small)
                if assistant.canCancelWork {
                    Button("Cancel") { assistant.cancelWork() }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                }
            } else if assistant.savedAddress != nil {
                Button("Reconnect") { assistant.startReconnect() }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .primary, large: true))
                Menu {
                    Group {
                        Button { showsAssistantPairing = true } label: {
                            Label("Pair a Different Mac", systemImage: "link.badge.plus")
                        }
                        Divider()
                        Button(role: .destructive) { confirmForgetAssistant = true } label: {
                            Label("Forget Saved Assistant…", systemImage: "trash")
                        }
                    }
                    .macMenuIcons()
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Assistant options")
            } else {
                Button("Pair Assistant") { showsAssistantPairing = true }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .primary, large: true))
            }
        }
        .padding(14)
        .macCard(radius: 18, interactive: true)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Trusted tab

    private var trustedTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pageHeader(meta: "Approved with a fingerprint",
                           title: "Trusted Macs",
                           lede: "Macs you approved reconnect without asking. Forget one and it asks for approval again.")
                MacTrustedMacsList(
                    model: trustedVM,
                    deviceFingerprint: Self.usesSampleHosts ? MacSampleHosts.fingerprint(9)
                        : environment.clientIdentity.publicKeyFingerprint,
                    samplePeers: Self.usesSampleHosts ? MacSampleHosts.peers : nil,
                    signIns: Self.usesSampleHosts ? MacSampleHosts.signIns : screenSharingLibrary.savedHosts,
                    onEditSignIn: { saved in
                        editingScreenSharingHost = saved
                        showsScreenSharingSheet = true
                    },
                    onForgetSignIn: { screenSharingLibrary.forgetHost($0.id) }
                )
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
    }

    private var errorBannerMessage: String? {
        if let message = coordinator.errorMessage, coordinator.phase == .error || coordinator.phase == .idle {
            return message
        }
        // A permission-blocked host sets `phase == .error` and `blockedState`
        // but leaves `errorMessage` nil, so without this fallback the banner
        // would be empty and the user would get no guidance about granting
        // Screen Recording / Accessibility on the host.
        if coordinator.phase == .error, let blocked = coordinator.blockedState {
            return blocked.message
        }
        return hostsVM.connectionMessage
    }

    // MARK: - Manual entry

    private var manualEntryBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Add a Mac by IP, hostname, or vnc:// — 192.168.1.20:9471", text: $manualAddress)
                .textFieldStyle(.plain)
                .font(MacBrand.mono(12.5))
                .focused($manualFieldFocused)
                // Return submits only while this field has focus. It used to be
                // the window's default action, so Return anywhere on the screen
                // meant "Add" — including while a host was selected.
                .onSubmit(addManualHost)
                // A stale "Invalid address" shouldn't linger while the user is
                // already fixing the input.
                .onChange(of: manualAddress) { _ in manualAddError = nil }
                .accessibilityLabel("Add a Mac by IP address or hostname")

            if let manualAddError {
                HStack(spacing: 6) {
                    MacStatusDot(tone: .attention)
                    Text(manualAddError)
                        .font(.callout)
                }
            }
            Button("Add", action: addManualHost)
                .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                .disabled(manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 42)
        .macCard(radius: 21)
        .frame(maxWidth: 1100)
        .padding(.horizontal, 32)
        .padding(.top, 6)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Connecting overlay

    private var connectingOverlay: some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
            VStack(spacing: 14) {
                if let confirmation = coordinator.pendingHostConfirmation {
                    hostConfirmation(confirmation)
                } else {
                    ProgressView().controlSize(.large)
                    Text(connectingStatusText)
                        .font(.system(size: 18, weight: .semibold))
                    Text("If this is the first connection, approve this Mac in Vamp Sync on the other computer.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                    if coordinator.hostUsesLegacyHandshake {
                        HStack(alignment: .top, spacing: 6) {
                            MacStatusDot(tone: .attention)
                            Text(ClientSessionCoordinator.legacyHostNotice)
                                .font(.callout)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: 380)
                    }
                }
                Button("Cancel") {
                    Task { await coordinator.disconnect() }
                }
                .buttonStyle(MacCapsuleButtonStyle(kind: .glass, large: true))
                .keyboardShortcut(.cancelAction)
                .padding(.top, 2)
            }
            .padding(30)
            .frame(maxWidth: 460)
            .macCard(radius: 22, interactive: true)
        }
    }

    /// Pairing is paused until the user has compared the other Mac's fingerprint, or has
    /// accepted a Vamp Sync too old to prove its identity. Deliberately no default-action
    /// shortcut: Return must not confirm a fingerprint nobody looked at.
    @ViewBuilder
    private func hostConfirmation(_ confirmation: PendingHostConfirmation) -> some View {
        let isOlderSync = confirmation.fingerprint == nil
        MacMetaLabel(text: isOlderSync ? "Older Vamp Sync" : "Check the code")
        Text(isOlderSync ? "Older Vamp Sync on \(confirmation.hostName)" : "Is this your Mac?")
            .font(.system(size: 18, weight: .semibold))
        Text(isOlderSync
             ? "It can’t prove its identity before pairing. Update Vamp Sync on that Mac, or connect anyway."
             : "Compare this with the Host fingerprint in Vamp Sync on \(confirmation.hostName). Continue only if every group matches.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)
        if let fingerprint = confirmation.fingerprint {
            MacFingerprintChunks(fingerprint: fingerprint, large: true)
                .frame(maxWidth: 400)
                .accessibilityLabel("Mac fingerprint")
        }
        Button(isOlderSync ? "Connect Anyway" : "It Matches") { coordinator.confirmPendingHost() }
            .buttonStyle(MacCapsuleButtonStyle(kind: .primary, large: true))
    }

    private var connectingStatusText: String {
        switch coordinator.phase {
        case .connecting: return "Connecting…"
        case .signalingConnected: return "Contacting host…"
        case .negotiating: return "Waiting for host approval…"
        default: return "Connecting…"
        }
    }

    // MARK: - Actions

    private func beginRename(_ row: DiscoveredHostRow) {
        renameText = nicknames.displayName(for: row.endpoint)
        renamingHost = row
    }

    private func macScreenSharingCard(saved: SavedScreenSharingHost, isPrimary: Bool) -> some View {
        let reachable = isScreenSharingReachable(saved)
        let subtitle = saved.usesSSHTunnel ? "Screen Sharing · SSH tunnel" : (saved.isTailscale ? "Screen Sharing · Tailscale" : "Screen Sharing · \(saved.hostname)")
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "display")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 36, height: 36)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(saved.displayName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(MacBrand.mono(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                MacStatusDot(tone: reachable ? .live : .idle)
            }
            HStack(spacing: 8) {
                Button("Connect") {
                    guard allowsNewSession() else {
                        onSessionBlocked()
                        return
                    }
                    let pw = screenSharingLibrary.savedPassword(for: saved.id) ?? ""
                    if !pw.isEmpty || saved.authMode == .none {
                        screenSharing.connect(host: saved, password: pw)
                    } else {
                        editingScreenSharingHost = saved
                        showsScreenSharingSheet = true
                    }
                }
                .buttonStyle(MacCapsuleButtonStyle(kind: isPrimary ? .primary : .glass))

                Spacer()

                Button("Edit") {
                    editingScreenSharingHost = saved
                    showsScreenSharingSheet = true
                }
                .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
            }
        }
        .padding(14)
        .macCard(radius: 16, interactive: true)
        .contextMenu {
            Section(saved.displayName) {
                Button {
                    openWindow(value: MacSessionWindowTarget(
                        hostID: saved.id,
                        hostName: saved.displayName,
                        kind: .screenSharing,
                        instanceID: UUID()
                    ))
                } label: {
                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                }
                Button {
                    editingScreenSharingHost = saved
                    showsScreenSharingSheet = true
                } label: {
                    Label("Edit Connection…", systemImage: "pencil")
                }
            }
            .macMenuIcons()
            Section {
                Button(role: .destructive) {
                    screenSharingLibrary.forgetHost(saved.id)
                } label: {
                    Label("Forget This Mac", systemImage: "trash")
                }
            }
            .macMenuIcons()
        }
    }

    private func macNearbyScreenSharingCard(nearby: DiscoveredRFBHost) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 36, height: 36)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(nearby.displayName)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text("Screen Sharing · Nearby · no Mac app")
                        .font(MacBrand.mono(11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                MacStatusDot(tone: .live)
            }
            HStack {
                Button("Sign in & Connect") {
                    prefilledScreenSharingAddress = nearby.port == 5900 ? nearby.connectHost : "\(nearby.connectHost):\(nearby.port)"
                    editingScreenSharingHost = nil
                    showsScreenSharingSheet = true
                }
                .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                Spacer()
            }
        }
        .padding(14)
        .macCard(radius: 16, interactive: true)
    }

    private func addManualHost() {
        let address = manualAddress.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return }
        if Self.isScreenSharingAddress(address) {
            manualAddError = nil
            prefilledScreenSharingAddress = address
            editingScreenSharingHost = nil
            manualAddress = ""
            showsScreenSharingSheet = true
            return
        }
        if let row = hostsVM.addManualHost(address: address) {
            manualAddError = nil
            manualAddress = ""
            connect(to: row)
        } else {
            manualAddError = "Invalid address"
        }
    }

    private static func isScreenSharingAddress(_ address: String) -> Bool {
        let lower = address.lowercased()
        if lower.hasPrefix("vnc://") || lower.hasPrefix("rfb://") || lower.hasPrefix("screensharing://") {
            return true
        }
        // Only inspect explicit ports (leaving Sync :9471/:9473 and bare hosts on Sync).
        let hasExplicitPort: Bool
        if lower.hasPrefix("[") {
            hasExplicitPort = lower.contains("]:")
        } else {
            hasExplicitPort = lower.filter({ $0 == ":" }).count == 1
        }
        guard hasExplicitPort, let parsed = SavedScreenSharingHost.parseAddress(address) else {
            return false
        }
        return (5900...5999).contains(parsed.port)
    }

    private func connect(to row: DiscoveredHostRow) {
        guard resolvingHostID == nil, !isConnecting else { return }
        guard allowsNewSession() else {
            onSessionBlocked()
            return
        }
        // Remind to enable the VPN before attempting a Tailscale/relay address —
        // a ts.net / 100.x host (or a hostname resolving to one via DNS) won't
        // resolve/reach without Tailscale connected.
        if coordinator.tailscaleVPNStatus == .inactive {
            if isRelay(row) {
                pendingTailscaleHost = row
                return
            }
            resolvingHostID = row.id
            Task { @MainActor in
                defer {
                    if resolvingHostID == row.id { resolvingHostID = nil }
                }
                if await MacDistributionPolicy.resolveIsTailnetDestination(row.endpoint.hostname),
                   coordinator.tailscaleVPNStatus == .inactive {
                    pendingTailscaleHost = row
                } else {
                    startConnect(to: row)
                }
            }
            return
        }
        startConnect(to: row)
    }

    /// Starts the session for `row`, after any pre-connect guards have passed.
    private func startConnect(to row: DiscoveredHostRow) {
        hostsVM.connect(to: row)
        let hostPrefs = MacConnectionPreferenceStore().load(for: MacHostNicknameStore.key(for: row.endpoint))
        let preset = hostPrefs.resolvedQualityPreset(
            fallback: environment.effectivePreferredQualityPreset,
            supportsUltra: environment.isUltraQualityEntitled
        )
        Task {
            await coordinator.connect(to: row.endpoint, qualityPreset: preset)
            if coordinator.phase == .receiving || coordinator.phase == .waitingForMedia {
                hostsVM.markHostConnected(row.id)
            }
        }
    }

    /// A relay host is reachable only over Tailscale (a ts.net name, 100.64.0.0/10 CGNAT,
    /// or fd7a:115c:a1e0:: IPv6), so connecting to one needs the VPN up first.
    private func isRelay(_ row: DiscoveredHostRow) -> Bool {
        MacDistributionPolicy.isTailnetDestination(row.endpoint.hostname)
    }

    /// Opens the Tailscale app via its URL scheme (macOS uses NSWorkspace, not UIApplication).
    private func openTailscaleApp() {
        if let url = URL(string: "tailscale://") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Wake on LAN

    /// A host can be woken when it's offline but we still know how to reach it —
    /// a saved MAC (magic packet) or a Bonjour name (Sleep Proxy / Wake-on-Demand).
    private func canWake(_ row: DiscoveredHostRow) -> Bool {
        !row.isAvailable
            && (row.endpoint.metadata.macAddress != nil || row.endpoint.bonjourServiceName != nil)
    }

    private func sendWake(_ row: DiscoveredHostRow) {
        let mac = row.endpoint.metadata.macAddress
        let bonjourName = row.endpoint.bonjourServiceName
        guard mac != nil || bonjourName != nil else { return }
        wakingHostID = row.id
        let targetHost = row.endpoint.hostname
        Task {
            // WakeCoordinator fires both paths in parallel — magic packet (Ethernet / Intel)
            // and the Bonjour resolve that triggers the LAN Sleep Proxy (the only path that
            // wakes Apple-Silicon Macs on Wi-Fi) — and reports what was actually dispatched.
            let outcome = await WakeCoordinator().wake(
                macAddress: mac,
                bonjourServiceName: bonjourName,
                targetHost: targetHost,
                wakeSupported: row.endpoint.metadata.wakeSupported
            )
            if wakingHostID == row.id { wakingHostID = nil }
            showWakeFeedback(outcome)
        }
    }

    private func showWakeFeedback(_ outcome: WakeCoordinator.Outcome) {
        let message = outcome.userMessage
        MacBrand.announce(message)
        withAnimation(MacBrand.motion(.easeOut(duration: 0.2))) {
            wakeFeedback = message
            wakeFeedbackIsError = outcome.isError
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            if wakeFeedback == message {
                withAnimation(MacBrand.motion(.easeOut(duration: 0.25))) { wakeFeedback = nil }
            }
        }
    }

    private func wakeToast(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 10) {
            MacStatusDot(tone: isError ? .attention : .live)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: 460)
        .macCard(radius: 14)
        .padding(.horizontal, 24)
    }
}

// MARK: - Toolbar tabs

/// Option D from the redesign: sections live in the toolbar, not a sidebar.
/// Every tab maps to something real: discovered Macs, Vamp Assistant, trusted Macs.
private struct MacHomeTabs: View {
    @Binding var selection: MacHostsScreen.Tab
    let showsAssistant: Bool
    let macCount: Int
    let assistantIsSaved: Bool
    let trustedCount: Int

    var body: some View {
        HStack(spacing: 2) {
            tab(.macs, title: "Macs", systemImage: "desktopcomputer", count: macCount)
            if showsAssistant {
                tab(.assistant, title: "Assistant", systemImage: "sparkles", count: nil)
            }
            tab(.trusted, title: "Trusted", systemImage: "checkmark.shield", count: trustedCount)
        }
        .padding(3)
        .macCard(radius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sections")
    }

    private func tab(_ value: MacHostsScreen.Tab, title: String, systemImage: String, count: Int?) -> some View {
        let isSelected = selection == value
        return Button {
            selection = value
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(MacBrand.mono(10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background {
                if isSelected {
                    Capsule().fill(Color.primary.opacity(0.12))
                        .overlay(Capsule().strokeBorder(MacBrand.hairline, lineWidth: 0.5))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

// MARK: - Discovery pieces

/// Concentric rings with a sweep while a scan is running; still under Reduce Motion.
private struct DiscoveryRadar: View {
    var isScanning: Bool
    var isBlocked: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(Color.primary.opacity(0.06), lineWidth: 1).frame(width: 232, height: 232)
            Circle().strokeBorder(Color.primary.opacity(0.09), lineWidth: 1).frame(width: 168, height: 168)
            Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1).frame(width: 104, height: 104)
            if isScanning && !reduceMotion {
                Circle()
                    .fill(AngularGradient(gradient: Gradient(stops: [
                        .init(color: Color.primary.opacity(0.18), location: 0),
                        .init(color: .clear, location: 0.24),
                        .init(color: .clear, location: 1),
                    ]), center: .center))
                    .frame(width: 232, height: 232)
                    .mask(Circle().strokeBorder(Color.black, lineWidth: 82))
                    .rotationEffect(.degrees(spin ? 360 : 0))
                    .animation(.linear(duration: 3.2).repeatForever(autoreverses: false), value: spin)
                    .onAppear { spin = true }
                    .onDisappear { spin = false }
                Circle().fill(MacBrand.live).frame(width: 7, height: 7)
                    .shadow(color: MacBrand.live.opacity(0.7), radius: 6)
                    .offset(x: -74, y: -42)
            }
            Image(systemName: isBlocked ? "wifi.exclamationmark" : "desktopcomputer")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 64, height: 64)
                .macCard(radius: 18)
        }
        .frame(width: 232, height: 232)
        .accessibilityHidden(true)
    }
}

private struct DiscoveryChecklistRow<Trailing: View>: View {
    enum Mark { case working, done, idle, add, blocked }
    let mark: Mark
    let title: String
    let detail: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            markView
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var markView: some View {
        ZStack {
            Circle().fill(Color.primary.opacity(0.06))
            Circle().strokeBorder(MacBrand.hairline, lineWidth: 0.5)
            switch mark {
            case .working:
                ProgressView().controlSize(.mini).scaleEffect(0.8)
            case .done:
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(MacBrand.live)
            case .idle:
                MacStatusDot(tone: .idle)
            case .add:
                Image(systemName: "plus").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
            case .blocked:
                MacStatusDot(tone: .attention)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

// MARK: - Mac card

/// One Mac: a stylized display, its name and route, status, and one clear action.
/// The display and name are the card's main button; the footer holds the explicit
/// action so a nested button never swallows the card's click.
private struct MacHostCard: View {
    let row: DiscoveredHostRow
    /// The nickname if this Mac has one, otherwise the advertised name.
    let displayName: String
    let isRenamed: Bool
    let isBusy: Bool
    let canWake: Bool
    let isWaking: Bool
    /// Only the first available Mac carries the crimson primary; one primary action per screen.
    var isPrimary = true
    let onConnect: () -> Void
    let onWake: () -> Void
    let onRename: () -> Void
    let onResetName: () -> Void
    let onToggleSave: () -> Void
    let onOpenInNewWindow: () -> Void

    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @ObservedObject private var thumbnails = MacHostThumbnails.shared

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: primaryAction) {
                VStack(alignment: .leading, spacing: 10) {
                    // Status rides on the screen tile so the name gets the card's full width.
                    MacScreenTile(seed: row.endpoint.metadata.displayName, state: tileState,
                                  thumbnail: thumbnails.images[row.id])
                        .overlay(alignment: .topTrailing) {
                            MacStatusPill(title: statusTitle, tone: statusTone, onImage: true)
                                .padding(8)
                        }
                    details
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isActionable)
            .focused($isFocused)
            .help(actionHint)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(displayName)
            .accessibilityValue("\(productName), \(statusTitle), \(row.subtitle)")
            .accessibilityHint(actionHint)

            HStack(spacing: 8) {
                MacMetaLabel(text: footnote)
                Spacer(minLength: 6)
                actionButton
            }
            .padding(.horizontal, 4)
        }
        .padding(10)
        .padding(.bottom, 2)
        .macCard(radius: 18, interactive: true)
        .brightness(isHovering ? 0.02 : 0)
        .overlay {
            if isFocused {
                cardShape
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .allowsHitTesting(false)
            }
        }
        .animation(MacBrand.motion(.easeOut(duration: 0.15)), value: isHovering)
        .onHover { isHovering = $0 }
        .contextMenu {
            Section(displayName) {
                if row.isAvailable {
                    Button(action: onConnect) { Label("Connect", systemImage: "play.fill") }
                        .disabled(isBusy)
                    Button(action: onOpenInNewWindow) {
                        Label("Open in New Window", systemImage: "macwindow.badge.plus")
                    }
                } else if canWake {
                    Button(action: onWake) { Label(isWaking ? "Waking…" : "Wake", systemImage: "sunrise") }
                        .disabled(isWaking)
                }
            }
            .macMenuIcons()
            Section {
                Button(action: onRename) { Label("Rename…", systemImage: "pencil") }
                if isRenamed {
                    Button(action: onResetName) {
                        Label("Reset to “\(row.endpoint.metadata.displayName)”", systemImage: "arrow.uturn.backward")
                    }
                }
                Button(action: onToggleSave) {
                    Label(row.isSaved ? "Remove from Saved" : "Save This Mac",
                          systemImage: row.isSaved ? "star.slash" : "star")
                }
            }
            .macMenuIcons()
        }
    }

    // MARK: Action

    /// Online hosts connect; a sleeping host that we know how to reach wakes.
    private var isActionable: Bool {
        if isBusy { return false }
        return row.isAvailable || (canWake && !isWaking)
    }

    private func primaryAction() {
        if row.isAvailable {
            onConnect()
        } else if canWake {
            onWake()
        }
    }

    private var actionHint: String {
        if row.isAvailable { return "Connect to \(displayName)" }
        if canWake { return "Send a wake signal to \(displayName)" }
        return "\(displayName) is offline and can’t be woken from here"
    }

    @ViewBuilder
    private var actionButton: some View {
        if isBusy {
            ProgressView().controlSize(.small)
        } else if row.isAvailable {
            Button("Connect", action: onConnect)
                .buttonStyle(MacCapsuleButtonStyle(kind: isPrimary ? .primary : .glass))
                .accessibilityLabel("Connect to \(displayName)")
        } else if canWake {
            Button(action: onWake) {
                Label(isWaking ? "Waking…" : "Wake", systemImage: "power")
            }
            .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
            .disabled(isWaking)
            .accessibilityLabel("Wake \(displayName)")
        } else {
            Button("Rename…", action: onRename)
                .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                .accessibilityLabel("Rename \(displayName)")
        }
    }

    // MARK: Pieces

    private var tileState: MacScreenTile.State {
        if row.isAvailable { return .ready }
        return canWake ? .asleep : .offline
    }

    private var statusTitle: String {
        if row.isAvailable { return "Online" }
        return canWake ? "Asleep" : "Offline"
    }

    private var statusTone: MacStatusTone {
        if row.isAvailable { return .live }
        return canWake ? .attention : .idle
    }

    private var footnote: String {
        if row.isAvailable { return productName }
        return canWake ? "Wake ready" : "Open Vamp Sync on it"
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if isRenamed {
                    Image(systemName: "pencil")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .help("Renamed on this Mac — the host still advertises “\(row.endpoint.metadata.displayName)”")
                }
                if row.isSaved {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Saved")
                }
            }
            Text(row.subtitle)
                .font(MacBrand.mono(11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// Vamp Sync shares one app window; Vamp Host shares the whole desktop.
    /// They are indistinguishable in the grid otherwise, and picking the wrong
    /// one is the difference between a desktop and an app browser.
    private var productName: String {
        let capabilities = row.endpoint.metadata.capabilities
        if capabilities.contains(.supportsAppStreaming), !capabilities.contains(.supportsMultiDisplay) {
            return capabilities.contains(.supportsDesktopControl) ? "Desktop + Apps" : "Apps · Update Sync"
        }
        return "Legacy host"
    }
}

// MARK: - Rename

/// Renames a Mac locally. The host keeps advertising its own name; this is a
/// label for this Mac only, so the sheet says so rather than implying it edits
/// the remote machine.
private struct MacRenameHostSheet: View {
    let advertisedName: String
    @Binding var text: String
    let onCancel: () -> Void
    let onSave: () -> Void

    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Mac")
                .font(.headline)

            TextField("Name", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($fieldFocused)
                .onSubmit(onSave)
                .accessibilityLabel("Name for this Mac")

            Text("Shown only on this Mac. \(advertisedName) keeps its own name; leave the field empty to go back to it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: onSave)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(MacBrand.crimson)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { fieldFocused = true }
    }
}

/// Fictional Macs for store screenshots (see `MacHostsScreen.usesSampleHosts`).
enum MacSampleHosts {
    static let rows: [DiscoveredHostRow] = [
        row("Studio Mac mini", host: "192.168.1.20", id: "6F1D2C55-0A4B-4E7E-9E61-1C2B3D4E5F60", available: true, saved: true),
        row("Design MacBook Pro", host: "192.168.1.44", id: "6F1D2C55-0A4B-4E7E-9E61-1C2B3D4E5F61", available: true, saved: false),
        row("Office iMac", host: "192.168.1.31", id: "6F1D2C55-0A4B-4E7E-9E61-1C2B3D4E5F62", available: false, saved: true,
            macAddress: "a2:4f:91:3c:7e:d0"),
    ]

    static let peers: [TrustedPeer] = rows.prefix(2).enumerated().map { index, row in
        TrustedPeer(id: row.endpoint.metadata.hostID, displayName: row.endpoint.metadata.displayName,
                    fingerprint: fingerprint(index), lastSeenAt: Date(timeIntervalSinceNow: Double(index) * -90_000 - 7_200))
    }
    static let signIns = [SavedScreenSharingHost(displayName: "Office iMac", hostname: "192.168.1.31", username: "studio")]

    static func fingerprint(_ seed: Int) -> String {
        (0..<32).map { String(format: "%02x", ($0 * 73 + seed * 41 + 19) % 256) }.joined()
    }

    private static func row(_ name: String, host: String, id: String, available: Bool, saved: Bool,
                            macAddress: String? = nil) -> DiscoveredHostRow {
        let metadata = HostAdvertisementMetadata(
            protocolVersion: 1, hostID: UUID(uuidString: id)!, displayName: name, appVersion: "4.0.0",
            signalingPort: 9471,
            capabilities: [.supportsH264, .supportsHEVC, .supportsAppStreaming, .supportsDesktopControl, .supportsMacClient],
            availability: available ? .available : .unavailable, macAddress: macAddress, wakeSupported: macAddress != nil)
        return DiscoveredHostRow(endpoint: ResolvedHostEndpoint(hostname: host, port: 9471, metadata: metadata),
                                 lastSeen: Date(), isAvailable: available, isSaved: saved)
    }
}
