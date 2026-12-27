import SwiftUI
import ScreenSharingRFB
import SharedModels
import SharedUtilities
import AVFoundation
import VisionKit

enum ControlMacSource: String, CaseIterable, Identifiable {
    case sync, screenSharing, companion
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .sync: "Vamp Sync"
        case .screenSharing: "Screen Sharing"
        case .companion: "Vamp Companion"
        }
    }
    var subtitle: LocalizedStringKey {
        switch self {
        case .sync: "Desktop · Apps · Terminal"
        case .screenSharing: "No Mac app needed"
        case .companion: "Code pairing"
        }
    }
    var symbol: String {
        switch self {
        case .sync: "macwindow.on.rectangle"
        case .screenSharing: "display"
        case .companion: "sparkles.rectangle.stack"
        }
    }
}

/// QR contents populate a reviewable form. Scanning never connects or approves a device.
enum ControlPairingRoute: Equatable {
    /// Address plus the host fingerprint the code carried, when it has one.
    case sync(String, fingerprint: String?)
    case companion(BeetCodeRemoteEndpoint)

    static func parse(_ payload: String) -> Self? {
        if let endpoint = try? BeetCodeRemoteEndpoint.parsePairingLink(payload) {
            return .companion(endpoint)
        }
        if let link = VampHostPairingLink.parse(payload) { return .sync(link.address, fingerprint: link.fingerprint) }
        return nil
    }
}

struct ControlAddMacView: View {
    @ObservedObject var hosts: HostsListViewModel
    @ObservedObject var companion: BeetCodeRemoteSessionViewModel
    @ObservedObject var screenSharing: ScreenSharingLibraryViewModel
    let onConnectSync: (DiscoveredHostRow) -> Void
    let onConnectScreenSharing: (SavedScreenSharingHost, String) -> Void
    /// Optional preferred starting tab (e.g., from a Screen Sharing quick action).
    var initialSource: ControlMacSource? = nil
    /// Set when the view is a page of an open Duo rather than a sheet: Cancel calls it.
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var source: ControlMacSource
    @State private var didApplyInitialSource = false
    /// Vamp Companion pairing is an experimental option for a future app, off by default.
    @AppStorage(ControlExperiments.companionKey) private var companionEnabled = false
    @State private var syncAddress = ""
    /// The scanned code's address and host fingerprint. The fingerprint is used only while the
    /// address field still holds exactly what was scanned.
    @State private var scannedSync: (address: String, fingerprint: String)?
    @State private var companionAddress = ""
    @State private var code = ""
    // Screen Sharing (macOS built-in VNC / RFB) fields
    @State private var vncAddress = ""
    @State private var vncName = ""
    @State private var vncBonjourServiceName: String?
    @State private var pickedBonjourAddress: String?
    @State private var vncAuthMode: RFBAuthMode = .macAccount
    @State private var vncUsername = ""
    @State private var vncPassword = ""
    @State private var showVNCPassword = false
    @State private var vncRememberPassword = true
    @State private var useSSHTunnel = false
    @State private var sshHost = ""
    @State private var sshPort = "22"
    @State private var sshUsername = ""
    @State private var sshUseKeyAuth = true
    @State private var sshPassword = ""
    @State private var showSSHPassword = false
    @State private var copiedSSHKey = false
    @State private var copiedSSHKeyTask: Task<Void, Never>?
    @State private var isRefreshingNearby = false
    @State private var error: String?
    @State private var showsScanner = false
    @State private var showsGuide = false
    @State private var showsModeComparison = false
    @State private var showsScreenSharingSteps = false
    @State private var showsAddressTips = false
    @State private var showsAdvancedVNC = false
    @State private var pairingTask: Task<Void, Never>?
    @FocusState private var field: Field?
    private enum Field {
        case address, code, vncName, vncUsername, vncPassword
        case sshHost, sshUsername, sshPort, sshPassword
    }

    init(
        hosts: HostsListViewModel,
        companion: BeetCodeRemoteSessionViewModel,
        screenSharing: ScreenSharingLibraryViewModel,
        onConnectSync: @escaping (DiscoveredHostRow) -> Void,
        onConnectScreenSharing: @escaping (SavedScreenSharingHost, String) -> Void,
        initialSource: ControlMacSource? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.hosts = hosts
        self.companion = companion
        self.screenSharing = screenSharing
        self.onConnectSync = onConnectSync
        self.onConnectScreenSharing = onConnectScreenSharing
        self.initialSource = initialSource
        self.onClose = onClose
        _source = State(initialValue: initialSource ?? .sync)
    }

    private var availableSources: [ControlMacSource] {
        companionEnabled ? [.sync, .screenSharing, .companion] : [.sync, .screenSharing]
    }
    private var nearby: [DiscoveredHostRow] {
        hosts.displayHosts.filter { $0.isAvailable && !$0.isTerminalOnlyHost }
    }
    private var nearbyScreenSharing: [DiscoveredRFBHost] {
        screenSharing.nearbyHosts
    }
    private var parsedSSHPort: UInt16? {
        let trimmed = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 22 }
        guard let port = UInt16(trimmed), port > 0 else { return nil }
        return port
    }
    private var effectiveSSHUsername: String {
        let explicit = sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return explicit }
        return vncAuthMode == .macAccount ? vncUsername.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }
    private var isSSHConfigValid: Bool {
        guard useSSHTunnel else { return true }
        let trimmedHost = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHost.isEmpty, SavedScreenSharingHost.parseAddress(trimmedHost) == nil {
            return false
        }
        guard parsedSSHPort != nil else { return false }
        guard !effectiveSSHUsername.isEmpty else { return false }
        if !sshUseKeyAuth && sshPassword.isEmpty { return false }
        return true
    }
    private var canConnect: Bool {
        if companion.isPairing { return false }
        switch source {
        case .sync:
            return !syncAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .screenSharing:
            guard SavedScreenSharingHost.parseAddress(vncAddress) != nil else { return false }
            let authOK: Bool
            switch vncAuthMode {
            case .macAccount:
                authOK = !vncUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !vncPassword.isEmpty
            case .vncPassword:
                authOK = !vncPassword.isEmpty
            case .none:
                authOK = true
            }
            return authOK && isSSHConfigValid
        case .companion:
            return !companionAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && code.count == 6
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: ControlDesign.section) {
                        header
                        sourcePicker
                        modeComparisonHelper
                        if source != .screenSharing {
                            scanTile
                        }
                        if source == .sync {
                            if !nearby.isEmpty { nearbyList } else { nearbyHint }
                        } else if source == .screenSharing {
                            if !nearbyScreenSharing.isEmpty { nearbyScreenSharingList }
                            screenSharingHint
                        }
                        addressCard
                        if let message = error ?? companion.lastError {
                            ControlNotice(message: ControlDesign.companionMessage(message))
                                .id("control.pairingError")
                                .accessibilityIdentifier("control.pairingError")
                        }
                        editionsCard
                    }
                    .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
                    .padding(.horizontal, ControlDesign.gutter).padding(.top, ControlDesign.gap).padding(.bottom, ControlDesign.section)
                    .frame(maxWidth: .infinity)
                    .animation(reduceMotion ? nil : .smooth, value: source)
                    .animation(reduceMotion ? nil : .smooth, value: canConnect)
                    .animation(reduceMotion ? nil : .smooth, value: useSSHTunnel)
                    .animation(reduceMotion ? nil : .smooth, value: showsAdvancedVNC)
                }
                .refreshable { await refreshNearby() }
                .onChange(of: error) { _, newValue in
                    guard newValue != nil else { return }
                    withAnimation(reduceMotion ? nil : .snappy) {
                        scrollProxy.scrollTo("control.pairingError", anchor: .center)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background { ControlBackground() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if field == nil {
                    connectBar
                        .disabled(companion.isPairing)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: field == nil)
            .navigationBarTitleDisplayMode(.inline)
            #if SCREENSHOTS
            .modifier(DisableDuoVerticalBarModifier())
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") {
                        pairingTask?.cancel()
                        companion.cancelConnectionAttempt()
                        if let onClose { onClose() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        field = nil
                        AppHaptics.selection()
                        showsGuide = true
                    } label: {
                        Label("Setup & pairing guide", systemImage: "questionmark.circle")
                    }
                    .accessibilityLabel("Setup & pairing guide")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    if canConnect {
                        Button(source == .companion ? "Pair" : "Connect", action: connect).fontWeight(.semibold)
                    } else {
                        Button("Done") { field = nil }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if companion.isPairing {
                    HStack(spacing: ControlDesign.stack) {
                        ProgressView().tint(ControlDesign.accent)
                        Text("Pairing with your Mac…").font(.subheadline.weight(.medium))
                        Spacer(minLength: 0)
                        Button("Cancel") { pairingTask?.cancel(); companion.cancelConnectionAttempt() }
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(ControlDesign.ink)
                    .padding(ControlDesign.inset).controlGlass(emphasis: .elevated).padding(ControlDesign.inset)
                    .frame(maxWidth: .infinity)
                    .background { ControlEdgeFade(edge: .bottom) }
                }
            }
        }
        .tint(ControlDesign.accent)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(companion.isPairing)
        .onDisappear {
            pairingTask?.cancel()
            copiedSSHKeyTask?.cancel()
        }
        .onChange(of: source) { _, _ in error = nil; companion.cancelConnectionAttempt() }
        .onChange(of: vncAddress) { _, newValue in
            if let picked = pickedBonjourAddress, newValue != picked {
                vncBonjourServiceName = nil
                pickedBonjourAddress = nil
            }
        }
        .onAppear {
            if !didApplyInitialSource {
                didApplyInitialSource = true
                if initialSource == nil && nearby.isEmpty && !nearbyScreenSharing.isEmpty {
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) {
                        source = .screenSharing
                    }
                }
            }
            if !companionEnabled && source == .companion { source = .sync }
            #if SCREENSHOTS
            if !UserDefaults.standard.bool(forKey: "VampScreenshotDisableLiveDiscovery") {
                screenSharing.refresh()
            }
            if UserDefaults.standard.bool(forKey: "VampScreenshotExpandSteps") {
                showsScreenSharingSteps = true
            }
            if UserDefaults.standard.bool(forKey: "VampScreenshotPrefillVNC") {
                vncAddress = "studio-mac.local"
                vncUsername = "alex"
                vncPassword = "demo-password"
                vncAuthMode = .macAccount
            }
            #else
            screenSharing.refresh()
            #endif
        }
        .sheet(isPresented: $showsGuide) {
            ControlGuideView(initialTopic: .setup)
                .controlPresentationSizing(.page)
        }
        .sheet(isPresented: $showsScanner) {
            ControlScannerView { payload in
                showsScanner = false
                switch ControlPairingRoute.parse(payload) {
                case .sync(let address, let fingerprint):
                    source = .sync; syncAddress = address; error = nil
                    scannedSync = fingerprint.map { (address, $0) }
                case .companion where !companionEnabled:
                    error = String(localized: "That’s a Vamp Companion code. Turn on Vamp Companion pairing in Settings > Experimental to use it.")
                case .companion(let endpoint):
                    source = .companion
                    companionAddress = endpoint.url.absoluteString
                    code = endpoint.pairingCode ?? ""
                    error = nil
                case nil:
                    error = String(localized: "That isn’t a Sync or Companion pairing code. Scan the code shown on your Mac, or enter its address below.")
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: ControlDesign.stack) {
            ControlGlassLogo()
            VStack(alignment: .leading, spacing: 4) {
                Text("Add a Mac").font(.title2.weight(.bold))
                    .foregroundStyle(ControlDesign.ink)
                    .accessibilityAddTraits(.isHeader)
                ControlMono(text: source == .screenSharing ? "Connect straight to macOS Screen Sharing" : "Choose how to connect", size: 9)
            }
        }
    }

    private var sourcePicker: some View {
        let stacksVertically = dynamicTypeSize.isAccessibilitySize
        let layout = stacksVertically
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ControlDesign.gap))
            : AnyLayout(HStackLayout(alignment: .top, spacing: ControlDesign.gap))
        return Group {
            if availableSources.count > 2 && !stacksVertically {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: ControlDesign.gap) {
                        ForEach(availableSources) { option in
                            ControlSourceTile(source: option, isSelected: source == option) {
                                AppHaptics.selection()
                                source = option
                            }
                            .frame(minWidth: 118)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        ForEach(availableSources) { option in
                            ControlSourceTile(source: option, isSelected: source == option) {
                                AppHaptics.selection()
                                source = option
                            }
                        }
                    }
                }
            } else {
                layout {
                    ForEach(availableSources) { option in
                        ControlSourceTile(source: option, isSelected: source == option) {
                            AppHaptics.selection()
                            source = option
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("control.source")
    }

    private var modeComparisonHelper: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            Button {
                AppHaptics.selection()
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    showsModeComparison.toggle()
                }
            } label: {
                HStack(spacing: ControlDesign.gap) {
                    Image(systemName: "questionmark.circle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ControlDesign.secondary)
                    Text("Not sure which to pick? Compare modes")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ControlDesign.secondary)
                        .rotationEffect(.degrees(showsModeComparison ? 90 : 0))
                }
                .padding(.horizontal, ControlDesign.inset)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .controlGlass(radius: ControlDesign.innerRadius, interactive: true)
            }
            .buttonStyle(.plain)
            .accessibilityValue(showsModeComparison ? Text("Expanded") : Text("Collapsed"))

            if showsModeComparison {
                ControlConnectionComparisonCard(
                    selectedSource: source,
                    onSelectSync: {
                        withAnimation(reduceMotion ? nil : .smooth) {
                            source = .sync
                            showsModeComparison = false
                        }
                    },
                    onSelectScreenSharing: {
                        withAnimation(reduceMotion ? nil : .smooth) {
                            source = .screenSharing
                            showsModeComparison = false
                        }
                    }
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var scanTile: some View {
        Button {
            field = nil
            showsScanner = true
        } label: {
            HStack(spacing: ControlDesign.stack) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 20, weight: .light)).foregroundStyle(ControlDesign.ink)
                    .frame(width: ControlDesign.tile, height: ControlDesign.tile)
                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Scan your Mac’s code").font(.headline).foregroundStyle(ControlDesign.ink)
                    Text(source == .sync ? "Vamp Sync shows it in its menu bar panel."
                                         : "Vamp Companion shows it with the pairing code.")
                        .font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: ControlDesign.gap)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(ControlDesign.secondary)
            }
            .padding(ControlDesign.inset)
            .contentShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
            .controlGlass(interactive: true)
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityIdentifier("control.scan")
    }

    private var nearbyHint: some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: "wifi")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ControlDesign.secondary)
                .frame(width: 28, height: 28)
                .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Not seeing your Mac nearby?")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.ink)
                Text("Open Vamp Sync on the same Wi-Fi (with Local Network allowed), or scan its QR code / enter a Tailscale address below.")
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
        .accessibilityElement(children: .combine)
    }

    private var nearbyList: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            HStack(spacing: ControlDesign.gap) {
                ControlPulseDot(color: ControlDesign.available, size: 6)
                ControlMono(text: "Nearby on your network")
            }
            .padding(.leading, ControlDesign.inset)
            ForEach(nearby) { host in
                Button {
                    field = nil
                    onConnectSync(host)
                } label: {
                    HStack(spacing: ControlDesign.stack) {
                        ControlSymbol().fill(ControlDesign.ink).frame(width: 18, height: 18)
                            .frame(width: ControlDesign.tile, height: ControlDesign.tile)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(host.title).font(.headline).foregroundStyle(ControlDesign.ink).lineLimit(1)
                            ControlMono(text: "Vamp Sync · Local network", size: 9)
                        }
                        Spacer(minLength: ControlDesign.gap)
                        Image(systemName: "arrow.right").font(.footnote.weight(.bold))
                            .foregroundStyle(ControlDesign.buttonInk)
                            .frame(width: ControlDesign.smallButtonHeight, height: ControlDesign.smallButtonHeight)
                            .background(ControlDesign.accent, in: Circle())
                    }
                    .padding(ControlDesign.inset)
                    .contentShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
                    .controlGlass(interactive: true)
                }
                .buttonStyle(ControlPressStyle())
                .accessibilityLabel(Text("\(host.title), Vamp Sync, local network"))
            }
        }
    }

    private var screenSharingHint: some View {
        let hasNearby = !nearbyScreenSharing.isEmpty
        return VStack(alignment: .leading, spacing: ControlDesign.gap) {
            HStack(alignment: .top, spacing: ControlDesign.stack) {
                Image(systemName: hasNearby ? "lightbulb" : "display")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .frame(width: 28, height: 28)
                    .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(hasNearby ? "Setting up another Mac?" : "Nothing to install on your Mac")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                    Text(hasNearby
                         ? "Turn on macOS Screen Sharing once on any Mac to see it nearby, or connect over Tailscale / SSH."
                         : "Turn on macOS Screen Sharing once, then connect over Wi-Fi, Tailscale, or SSH.")
                        .font(.footnote)
                        .foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ControlFlowLayout(spacing: ControlDesign.stack, rowSpacing: ControlDesign.gap) {
                Button {
                    AppHaptics.selection()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        showsScreenSharingSteps.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(showsScreenSharingSteps ? "Hide Mac setup & tips" : "3-step Mac setup & tips")
                            .font(.footnote.weight(.semibold))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .rotationEffect(.degrees(showsScreenSharingSteps ? 90 : 0))
                    }
                    .foregroundStyle(ControlDesign.ink)
                    .frame(minHeight: ControlDesign.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsScreenSharingSteps ? Text("Expanded") : Text("Collapsed"))

                if !hasNearby {
                    Button {
                        Task { await refreshNearby() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2.weight(.bold))
                            Text(isRefreshingNearby ? "Looking…" : "Look again")
                                .font(.footnote.weight(.semibold))
                        }
                        .foregroundStyle(ControlDesign.secondary)
                        .frame(minHeight: ControlDesign.minTouchTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRefreshingNearby)
                }
            }
            .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 40)

            if showsScreenSharingSteps {
                VStack(alignment: .leading, spacing: ControlDesign.gap) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. On your Mac, open System Settings → General → Sharing.")
                        Text("2. Turn on Screen Sharing, then click ⓘ and confirm “Allow access for” includes your account.")
                        Text("3. Tip: If Remote Management is on, turn it off first (macOS only allows one). You can copy the vnc:// address shown in Screen Sharing → ⓘ straight into the address box below.")
                    }
                    .font(.footnote)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    ControlCopyCommandChip(label: "Check Mac short username in Terminal", command: "whoami")
                    ControlCopyCommandChip(label: "Check .local hostname in Terminal", command: "scutil --get LocalHostName")
                    ControlCopyCommandChip(label: "Check Tailscale IP in Terminal", command: "tailscale ip -4")
                }
                .padding(.leading, 40)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
    }

    private var nearbyScreenSharingList: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            HStack(spacing: ControlDesign.gap) {
                ControlPulseDot(color: ControlDesign.available, size: 6)
                ControlMono(text: "Macs with Screen Sharing nearby")
                Spacer(minLength: 4)
                Button(isRefreshingNearby ? "Looking…" : "Look again") {
                    Task { await refreshNearby() }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ControlDesign.secondary)
                .disabled(isRefreshingNearby)
                .padding(.trailing, ControlDesign.gap)
            }
            .padding(.leading, ControlDesign.inset)
            ForEach(nearbyScreenSharing) { discovered in
                let formattedAddress = discovered.port == 5900 ? discovered.connectHost : "\(discovered.connectHost):\(discovered.port)"
                let isSelected = vncBonjourServiceName == discovered.displayName && vncAddress == formattedAddress
                let isAlreadySaved = screenSharing.savedHosts.contains { saved in
                    saved.bonjourServiceName?.caseInsensitiveCompare(discovered.displayName) == .orderedSame
                        || saved.hostname.caseInsensitiveCompare(discovered.hostname) == .orderedSame
                        || (discovered.resolvedIP != nil && saved.hostname == discovered.resolvedIP)
                }
                Button {
                    AppHaptics.selection()
                    vncAddress = formattedAddress
                    pickedBonjourAddress = formattedAddress
                    vncName = discovered.displayName
                    vncBonjourServiceName = discovered.displayName
                    error = nil
                    switch vncAuthMode {
                    case .macAccount: field = .vncUsername
                    case .vncPassword: field = .vncPassword
                    case .none: field = nil
                    }
                } label: {
                    HStack(spacing: ControlDesign.stack) {
                        Image(systemName: "display")
                            .font(.system(size: 17, weight: .medium)).foregroundStyle(ControlDesign.ink)
                            .frame(width: ControlDesign.tile, height: ControlDesign.tile)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(discovered.displayName).font(.headline).foregroundStyle(ControlDesign.ink).lineLimit(1)
                                if isAlreadySaved {
                                    ControlMono(text: "Saved", size: 8.5, color: ControlDesign.available)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(ControlDesign.available.opacity(0.14), in: Capsule())
                                }
                            }
                            ControlMono(text: "Screen Sharing · \(discovered.connectHost)", size: 9)
                        }
                        Spacer(minLength: ControlDesign.gap)
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(ControlDesign.available)
                        } else {
                            ControlCapsule(title: "Fill", style: .subtle)
                        }
                    }
                    .padding(ControlDesign.inset)
                    .contentShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
                    .controlGlass(interactive: true, emphasis: isSelected ? .control : .surface)
                    .overlay {
                        RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                            .strokeBorder(ControlDesign.available.opacity(isSelected ? 0.55 : 0), lineWidth: 1.2)
                    }
                }
                .buttonStyle(ControlPressStyle())
                .accessibilityLabel(Text("\(discovered.displayName), Screen Sharing, \(discovered.connectHost)\(isAlreadySaved ? ", already saved" : "")"))
                .accessibilityHint("Fills this Mac’s address into the sign-in form below")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            }
        }
    }

    private var addressCard: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            ControlMono(text: addressCardHeading)

            VStack(alignment: .leading, spacing: 5) {
                if source == .screenSharing {
                    fieldLabel("Mac address (IP, .local, vnc://, or Tailscale)")
                }
                Group {
                    switch source {
                    case .sync:
                        TextField("Mac’s private address", text: $syncAddress, prompt: Text(verbatim: "192.168.1.20:9471"))
                            .focused($field, equals: .address)
                            .accessibilityIdentifier("control.syncAddress")
                            .onSubmit(connect)
                    case .screenSharing:
                        TextField("Mac address or Tailscale IP", text: $vncAddress, prompt: Text(verbatim: "my-mac.local or 100.x.y.z"))
                            .focused($field, equals: .address)
                            .accessibilityIdentifier("control.vncAddress")
                            .onSubmit {
                                switch vncAuthMode {
                                case .macAccount: field = .vncUsername
                                case .vncPassword: field = .vncPassword
                                case .none: field = useSSHTunnel ? .sshHost : nil
                                }
                            }
                    case .companion:
                        TextField("Mac’s private address", text: $companionAddress, prompt: Text(verbatim: "192.168.1.20:9675"))
                            .focused($field, equals: .address)
                            .accessibilityIdentifier("control.companionAddress")
                            .onSubmit { field = .code }
                    }
                }
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .submitLabel(source == .sync || (source == .screenSharing && vncAuthMode == .none && !useSSHTunnel) ? .go : .next)
                .modifier(AddMacFieldChrome(isFocused: field == .address))
            }

            if source == .screenSharing {
                ControlChoiceRow(
                    key: "Sign-in method",
                    selection: $vncAuthMode,
                    options: [(.macAccount, "Mac Account"), (.vncPassword, "VNC Pass"), (.none, "None")]
                )

                Text(screenSharingAuthHint)
                    .font(.caption)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if vncAuthMode == .macAccount {
                    VStack(alignment: .leading, spacing: 5) {
                        fieldLabel("Mac short username (not your Apple ID email)")
                        TextField("Mac short username", text: $vncUsername, prompt: Text(verbatim: "alex"))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .textContentType(.username)
                            .focused($field, equals: .vncUsername)
                            .submitLabel(.next)
                            .onSubmit { field = .vncPassword }
                            .modifier(AddMacFieldChrome(isFocused: field == .vncUsername))
                    }
                }

                if vncAuthMode != .none {
                    VStack(alignment: .leading, spacing: 5) {
                        fieldLabel(vncAuthMode == .macAccount ? "Mac login password" : "VNC password (up to 8 chars)")
                        HStack(spacing: ControlDesign.gap) {
                            Group {
                                if showVNCPassword {
                                    TextField(
                                        vncAuthMode == .macAccount ? "Mac login password" : "VNC password",
                                        text: $vncPassword
                                    )
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                } else {
                                    SecureField(
                                        vncAuthMode == .macAccount ? "Mac login password" : "VNC password",
                                        text: $vncPassword
                                    )
                                }
                            }
                            .textContentType(.password)
                            .focused($field, equals: .vncPassword)
                            .submitLabel(useSSHTunnel ? .next : .go)
                            .onSubmit {
                                if useSSHTunnel { field = .sshHost } else { connect() }
                            }

                            Button {
                                AppHaptics.selection()
                                showVNCPassword.toggle()
                            } label: {
                                Image(systemName: showVNCPassword ? "eye.slash" : "eye")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(ControlDesign.secondary)
                                    .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(showVNCPassword ? "Hide password" : "Show password")
                        }
                        .modifier(AddMacFieldChrome(isFocused: field == .vncPassword))
                    }

                    Toggle("Save password in Keychain", isOn: $vncRememberPassword)
                        .toggleStyle(ControlSwitchStyle())
                }

                ControlRule()

                Button {
                    AppHaptics.selection()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        showsAdvancedVNC.toggle()
                    }
                } label: {
                    HStack(spacing: ControlDesign.gap) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ControlDesign.secondary)
                        Text(useSSHTunnel || !vncName.isEmpty
                             ? "Display name & SSH tunnel (active)"
                             : "Display name & SSH tunnel (optional)")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(ControlDesign.ink)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(ControlDesign.secondary)
                            .rotationEffect(.degrees(showsAdvancedVNC ? 90 : 0))
                    }
                    .frame(minHeight: ControlDesign.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsAdvancedVNC ? Text("Expanded") : Text("Collapsed"))

                if showsAdvancedVNC {
                    VStack(alignment: .leading, spacing: ControlDesign.stack) {
                        VStack(alignment: .leading, spacing: 5) {
                            fieldLabel("Display name (optional)")
                            TextField("Display name", text: $vncName, prompt: Text("Studio Mac"))
                                .focused($field, equals: .vncName)
                                .submitLabel(useSSHTunnel ? .next : .done)
                                .onSubmit { field = useSSHTunnel ? .sshHost : nil }
                                .modifier(AddMacFieldChrome(isFocused: field == .vncName))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Connect over SSH tunnel", isOn: $useSSHTunnel)
                                .toggleStyle(ControlSwitchStyle())
                            Text("Skip on home Wi-Fi or Tailscale. Only needed if port 5900 is blocked; forwards to 127.0.0.1:5900 on your Mac.")
                                .font(.caption)
                                .foregroundStyle(ControlDesign.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        if useSSHTunnel {
                            VStack(alignment: .leading, spacing: 5) {
                                fieldLabel("SSH server host (blank = use Mac address)")
                                TextField("SSH server host", text: $sshHost, prompt: Text(verbatim: "mac.example.ts.net"))
                                    .font(.system(.body, design: .monospaced))
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .keyboardType(.URL)
                                    .textContentType(.URL)
                                    .focused($field, equals: .sshHost)
                                    .submitLabel(.next)
                                    .onSubmit { field = .sshUsername }
                                    .modifier(AddMacFieldChrome(isFocused: field == .sshHost))
                            }

                            let sshRowLayout = dynamicTypeSize.isAccessibilitySize
                                ? AnyLayout(VStackLayout(alignment: .leading, spacing: ControlDesign.stack))
                                : AnyLayout(HStackLayout(alignment: .top, spacing: ControlDesign.gap))
                            sshRowLayout {
                                VStack(alignment: .leading, spacing: 5) {
                                    fieldLabel("SSH username")
                                    TextField("SSH username", text: $sshUsername, prompt: Text(verbatim: vncUsername.isEmpty ? "alex" : vncUsername))
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .textContentType(.username)
                                        .focused($field, equals: .sshUsername)
                                        .submitLabel(.next)
                                        .onSubmit { field = .sshPort }
                                        .modifier(AddMacFieldChrome(isFocused: field == .sshUsername))
                                }

                                VStack(alignment: .leading, spacing: 5) {
                                    fieldLabel("SSH port")
                                    TextField("Port", text: $sshPort, prompt: Text(verbatim: "22"))
                                        .font(.system(.body, design: .monospaced))
                                        .keyboardType(.numberPad)
                                        .focused($field, equals: .sshPort)
                                        .modifier(AddMacFieldChrome(isFocused: field == .sshPort))
                                }
                                .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 92)
                            }

                            ControlChoiceRow(
                                key: "SSH authentication",
                                selection: $sshUseKeyAuth,
                                options: [(true, "Ed25519 Key"), (false, "SSH Password")]
                            )

                            if sshUseKeyAuth {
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
                                    HStack(spacing: ControlDesign.gap) {
                                        Image(systemName: copiedSSHKey ? "checkmark.circle.fill" : "key.fill")
                                            .foregroundStyle(copiedSSHKey ? ControlDesign.available : ControlDesign.ink)
                                        Text(copiedSSHKey ? "Public Key Copied" : "Copy Vamp Control Public Key")
                                            .font(.subheadline.weight(.semibold))
                                        Spacer()
                                    }
                                    .foregroundStyle(ControlDesign.ink)
                                    .padding(.horizontal, ControlDesign.inset)
                                    .frame(minHeight: ControlDesign.lineHeight)
                                    .controlGlass(radius: ControlDesign.innerRadius, interactive: true, emphasis: .control)
                                }
                                .buttonStyle(ControlPressStyle())

                                Text("Enable System Settings → General → Sharing → Remote Login on your Mac (verify your user is allowed), then run this one-step command in Terminal on your Mac to authorize Vamp Control:")
                                    .font(.caption)
                                    .foregroundStyle(ControlDesign.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                ControlCopyCommandChip(
                                    label: "One-step SSH key install command",
                                    command: "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s\\n' '\(SSHTunnelKeyStore.authorizedKeysLine())' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
                                )
                            } else {
                                VStack(alignment: .leading, spacing: 5) {
                                    fieldLabel("SSH password")
                                    HStack(spacing: ControlDesign.gap) {
                                        Group {
                                            if showSSHPassword {
                                                TextField("SSH password", text: $sshPassword)
                                                    .textInputAutocapitalization(.never)
                                                    .autocorrectionDisabled()
                                            } else {
                                                SecureField("SSH password", text: $sshPassword)
                                            }
                                        }
                                        .textContentType(.password)
                                        .focused($field, equals: .sshPassword)
                                        .submitLabel(.go)
                                        .onSubmit(connect)

                                        Button {
                                            AppHaptics.selection()
                                            showSSHPassword.toggle()
                                        } label: {
                                            Image(systemName: showSSHPassword ? "eye.slash" : "eye")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(ControlDesign.secondary)
                                                .frame(width: ControlDesign.minTouchTarget, height: ControlDesign.minTouchTarget)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(showSSHPassword ? "Hide SSH password" : "Show SSH password")
                                    }
                                    .modifier(AddMacFieldChrome(isFocused: field == .sshPassword))
                                }
                            }
                        }
                    }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
            }

            if source == .companion {
                TextField("Six-digit pairing code", text: $code, prompt: Text(verbatim: "000000"))
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                    .font(.system(size: 22, weight: .medium, design: .monospaced)).tracking(8)
                    .multilineTextAlignment(.center)
                    .focused($field, equals: .code)
                    .accessibilityIdentifier("control.pairingCode")
                    .onChange(of: code) { _, value in
                        code = String(value.filter { $0 >= "0" && $0 <= "9" }.prefix(6))
                    }
                    .frame(minHeight: ControlDesign.rowHeight)
                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                    .overlay {
                        RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                            .strokeBorder(ControlDesign.ink.opacity(field == .code ? 0.45 : 0), lineWidth: 1)
                    }
            }

            Text(addressCardNote)
                .font(.footnote).foregroundStyle(ControlDesign.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(ControlDesign.inset)
        .controlGlass()
    }

    private func fieldLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(ControlDesign.secondary)
    }

    private func refreshNearby() async {
        guard !isRefreshingNearby else { return }
        isRefreshingNearby = true
        defer { isRefreshingNearby = false }
        screenSharing.refresh()
        await hosts.refresh()
    }

    private var screenSharingAuthHint: LocalizedStringKey {
        switch vncAuthMode {
        case .macAccount:
            "Recommended for macOS: use your short account username (Finder → Go → Home ⇧⌘H, or `whoami` in Terminal) and your Mac login password."
        case .vncPassword:
            "Legacy VNC password: only if you enabled “VNC viewers may control screen with password” in macOS Screen Sharing → ⓘ (or for Linux/Raspberry Pi VNC)."
        case .none:
            "Only for passwordless third-party VNC servers on a private network (macOS Screen Sharing always requires sign-in)."
        }
    }

    private var missingFieldsPrompt: LocalizedStringKey {
        switch source {
        case .sync:
            return "Scan your Mac’s QR code, tap a nearby Mac, or enter its address."
        case .screenSharing:
            if vncAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Tap a nearby Mac above or enter your Mac’s address."
            }
            if SavedScreenSharingHost.parseAddress(vncAddress) == nil {
                return "Enter a valid IP, .local hostname, vnc://, or Tailscale address (no spaces)."
            }
            switch vncAuthMode {
            case .macAccount:
                if vncUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "Enter your Mac’s short username (not your Apple ID email)."
                }
                if vncPassword.isEmpty {
                    return "Enter your Mac login password to connect."
                }
            case .vncPassword:
                if vncPassword.isEmpty {
                    return "Enter your VNC password to connect."
                }
            case .none:
                break
            }
            if useSSHTunnel {
                if !sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   SavedScreenSharingHost.parseAddress(sshHost) == nil {
                    return "Enter a valid SSH server host (or leave blank to use the Mac address)."
                }
                if parsedSSHPort == nil {
                    return "Enter a valid SSH port between 1 and 65535."
                }
                if effectiveSSHUsername.isEmpty {
                    return "Enter your SSH username under SSH tunnel."
                }
                if !sshUseKeyAuth && sshPassword.isEmpty {
                    return "Enter your SSH password (or switch to Ed25519 Key)."
                }
            }
            return "Ready to connect."
        case .companion:
            return "Enter your Mac’s address and the 6-digit pairing code."
        }
    }

    private var addressCardHeading: LocalizedStringKey {
        switch source {
        case .sync: "Or enter its address"
        case .screenSharing: "Mac Screen Sharing details"
        case .companion: "Address and pairing code"
        }
    }

    private var addressCardNote: LocalizedStringKey {
        switch source {
        case .sync:
            return "Use the address in Vamp Sync’s menu bar panel: a local IP (192.168.x.x), Tailscale IP (100.x.y.z), or MagicDNS name. Port 9471 is added automatically."
        case .screenSharing:
            if vncAuthMode == .none {
                return "Connects directly on port 5900 by default over LAN, Tailscale, or SSH — no cloud relay."
            }
            return vncRememberPassword
                ? "Passwords are saved strictly on this device in Apple Keychain and never sync over iCloud."
                : "Your password will be used for this session only and won’t be stored."
        case .companion:
            return "Use the address and code shown in Vamp Companion. Its usual port is 9675."
        }
    }

    @ViewBuilder
    private var editionsCard: some View {
        if source == .screenSharing {
            HStack(alignment: .top, spacing: ControlDesign.stack) {
                Image(systemName: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .frame(width: 28, height: 28)
                    .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Want H.264 video, Mac audio, or Terminal Mode later?")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                    Text("Screen Sharing needs nothing installed on your Mac. You can add Vamp Sync anytime for enhanced streaming.")
                        .font(.caption)
                        .foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlGlass()
            .accessibilityElement(children: .combine)
        } else {
            ControlPromoCard(
                title: "Need Vamp Sync?",
                detail: "The free website edition adds keyboard and pointer control. The Mac App Store edition is View Only."
            )
        }
    }

    /// Docked bottom action bar: stays visible with clear next-step guidance when incomplete.
    private var connectBar: some View {
        VStack(spacing: ControlDesign.gap) {
            ControlPrimaryButton(
                title: companion.isPairing ? "Pairing…" : (source == .companion ? "Pair Mac" : "Connect"),
                symbol: source == .companion ? "link" : "arrow.right",
                isDisabled: !canConnect,
                fillsWidth: false,
                action: connect
            )
            .accessibilityIdentifier("control.connect")

            if canConnect {
                ControlMono(
                    text: source == .screenSharing
                        ? (useSSHTunnel ? "Encrypted SSH tunnel → RFB · no cloud relay" : "Direct private RFB · no cloud relay")
                        : (source == .sync ? "Approve this device in Vamp Sync" : "Only pair with a Mac you recognize"),
                    size: 8.5
                )
            } else {
                Text(missingFieldsPrompt)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ControlDesign.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, ControlDesign.gutter)
            }
        }
        .padding(.vertical, ControlDesign.stack)
        .frame(maxWidth: .infinity)
        .background { ControlEdgeFade(edge: .bottom) }
    }

    private func connect() {
        guard canConnect else { return }
        field = nil
        error = nil
        switch source {
        case .sync:
            let scannedFingerprint = scannedSync?.address == syncAddress ? scannedSync?.fingerprint : nil
            guard let host = hosts.addManualHost(address: syncAddress, scannedFingerprint: scannedFingerprint),
                  !host.isTerminalOnlyHost else {
                error = String(localized: "Enter your Mac’s IP address or hostname, with a valid port if needed.")
                return
            }
            onConnectSync(host)

        case .screenSharing:
            guard let parsed = SavedScreenSharingHost.parseAddress(vncAddress) else {
                error = String(localized: "Enter your Mac’s IP address, .local name, or Tailscale address (optional :port).")
                return
            }
            let trimmedName = vncName.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalName = trimmedName.isEmpty ? parsed.hostname : trimmedName
            let tunnelConfig: SSHTunnelConfiguration?
            if useSSHTunnel {
                let rawSSHHost = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveSSHHost: String
                if rawSSHHost.isEmpty {
                    effectiveSSHHost = parsed.hostname
                } else if let parsedSSH = SavedScreenSharingHost.parseAddress(rawSSHHost) {
                    effectiveSSHHost = parsedSSH.hostname
                } else {
                    error = String(localized: "Enter a valid SSH server address (or leave blank to use your Mac’s address).")
                    return
                }
                guard let effectiveSSHPort = parsedSSHPort else {
                    error = String(localized: "Enter a valid SSH port between 1 and 65535.")
                    return
                }
                let effectiveSSHUser = effectiveSSHUsername
                guard !effectiveSSHUser.isEmpty else {
                    error = String(localized: "Enter your SSH username to connect over an SSH tunnel.")
                    return
                }
                if !sshUseKeyAuth && sshPassword.isEmpty {
                    error = String(localized: "Enter your SSH password, or switch SSH auth to Ed25519 Key.")
                    return
                }
                tunnelConfig = SSHTunnelConfiguration(
                    enabled: true,
                    sshHost: effectiveSSHHost,
                    sshPort: effectiveSSHPort,
                    sshUsername: effectiveSSHUser,
                    usePublicKeyAuth: sshUseKeyAuth,
                    remoteTargetHost: "127.0.0.1",
                    remoteTargetPort: parsed.port
                )
            } else {
                tunnelConfig = nil
            }
            let host = SavedScreenSharingHost(
                displayName: finalName,
                hostname: parsed.hostname,
                port: parsed.port,
                username: vncAuthMode == .macAccount ? vncUsername.trimmingCharacters(in: .whitespacesAndNewlines) : "",
                authMode: vncAuthMode,
                remembersPassword: vncAuthMode == .none ? false : vncRememberPassword,
                bonjourServiceName: vncBonjourServiceName,
                sshTunnel: tunnelConfig
            )
            let sessionPassword = vncAuthMode == .none ? "" : vncPassword
            let storedPassword = (vncAuthMode == .none || !vncRememberPassword) ? "" : vncPassword
            let saved = screenSharing.saveHost(host, password: storedPassword)
            if useSSHTunnel && !sshUseKeyAuth && !sshPassword.isEmpty {
                SSHTunnelKeyStore.saveSSHPassword(sshPassword, for: saved.id)
            }
            onConnectScreenSharing(saved, sessionPassword)

        case .companion:
            do {
                let address = companionAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidate = address.contains("://") ? address : "http://\(address)"
                guard var components = URLComponents(string: candidate) else { throw BeetCodeRemoteError.invalidAddress }
                if components.port == nil { components.port = 9675 }
                let endpoint = try BeetCodeRemoteEndpoint.parse(address: components.string ?? candidate, pairingCode: code)
                pairingTask = Task { await companion.pair(address: endpoint.url.absoluteString, code: code) }
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct AddMacFieldChrome: ViewModifier {
    let isFocused: Bool
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, ControlDesign.inset)
            .frame(minHeight: ControlDesign.lineHeight)
            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
            .overlay {
                RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                    .strokeBorder(ControlDesign.ink.opacity(isFocused ? 0.5 : 0), lineWidth: 1)
            }
    }
}

private struct ControlSourceTile: View {
    let source: ControlMacSource
    let isSelected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: ControlDesign.stack) {
                HStack {
                    Image(systemName: source.symbol)
                        .font(.system(size: 18, weight: .medium))
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(isSelected ? ControlDesign.ink : ControlDesign.secondary.opacity(0.6))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(source.title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
                    ControlMono(text: source.subtitle, size: 8.5)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(ControlDesign.ink)
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
            .controlGlass(interactive: true, emphasis: isSelected ? .control : .surface)
            .overlay {
                RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                    .strokeBorder(ControlDesign.ink.opacity(isSelected ? 0.55 : 0), lineWidth: 1.2)
            }
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(source.title))
        .accessibilityValue(Text(source.subtitle))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct ControlScannerView: View {
    let onPayload: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    @State private var checkedAccess = false
    @State private var scanningError: String?

    var body: some View {
        NavigationStack {
            Group {
                if authorized && DataScannerViewController.isSupported && DataScannerViewController.isAvailable && scanningError == nil {
                    ControlNativeScanner(onPayload: onPayload, onError: { scanningError = $0 })
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView {
                        Label("Use your Mac’s address", systemImage: "qrcode.viewfinder")
                    } description: {
                        Text(scanningError ?? (checkedAccess && !authorized
                             ? "Allow camera access in Settings to scan, or enter the address and code manually."
                             : "Camera scanning isn’t available here. You can still enter your Mac’s address and pairing code."))
                    } actions: {
                        if checkedAccess && !authorized {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                            }.buttonStyle(.bordered)
                        }
                        if authorized && scanningError != nil {
                            Button("Try again") { scanningError = nil }.buttonStyle(.bordered)
                        }
                        Button("Enter manually") { dismiss() }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .background { ControlBackground() }
            .navigationTitle("Scan Mac’s code").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .task {
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                authorized = await AVCaptureDevice.requestAccess(for: .video)
            }
            checkedAccess = true
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            }
        }
    }
}

private struct ControlNativeScanner: UIViewControllerRepresentable {
    let onPayload: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPayload: onPayload, onError: onError) }
    func makeUIViewController(context: Context) -> Container {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isGuidanceEnabled: true, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return Container(scanner: scanner, coordinator: context.coordinator)
    }
    func updateUIViewController(_ controller: Container, context: Context) {}
    static func dismantleUIViewController(_ controller: Container, coordinator: Coordinator) { controller.scanner.stopScanning() }

    final class Container: UIViewController {
        let scanner: DataScannerViewController
        let coordinator: Coordinator
        init(scanner: DataScannerViewController, coordinator: Coordinator) {
            self.scanner = scanner
            self.coordinator = coordinator
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(scanner)
            scanner.view.frame = view.bounds
            scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scanner.view)
            scanner.didMove(toParent: self)
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !coordinator.didRead else { return }
            do { try scanner.startScanning() }
            catch { coordinator.onError(error.localizedDescription) }
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            scanner.stopScanning()
        }
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onPayload: (String) -> Void
        let onError: (String) -> Void
        var didRead = false
        init(onPayload: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onPayload = onPayload
            self.onError = onError
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !didRead else { return }
            for case .barcode(let barcode) in addedItems {
                guard let value = barcode.payloadStringValue else { continue }
                didRead = true
                scanner.stopScanning()
                onPayload(value)
                break
            }
        }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            onError(error.localizedDescription)
        }
    }
}
