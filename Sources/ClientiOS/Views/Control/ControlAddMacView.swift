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
    /// Set when the view is a page of an open Duo rather than a sheet: Cancel calls it.
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var source = ControlMacSource.sync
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
    @State private var vncAuthMode: RFBAuthMode = .macAccount
    @State private var vncUsername = ""
    @State private var vncPassword = ""
    @State private var vncRememberPassword = true
    @State private var useSSHTunnel = false
    @State private var sshHost = ""
    @State private var sshPort = "22"
    @State private var sshUsername = ""
    @State private var sshUseKeyAuth = true
    @State private var sshPassword = ""
    @State private var copiedSSHKey = false
    @State private var error: String?
    @State private var showsScanner = false
    @State private var showsGuide = false
    @State private var showsModeComparison = false
    @State private var showsScreenSharingSteps = false
    @State private var pairingTask: Task<Void, Never>?
    @FocusState private var field: Field?
    private enum Field { case address, code, vncName, vncUsername, vncPassword }

    private var availableSources: [ControlMacSource] {
        companionEnabled ? [.sync, .screenSharing, .companion] : [.sync, .screenSharing]
    }
    private var nearby: [DiscoveredHostRow] {
        hosts.displayHosts.filter { $0.isAvailable && !$0.isTerminalOnlyHost }
    }
    private var nearbyScreenSharing: [DiscoveredRFBHost] {
        screenSharing.nearbyHosts
    }
    private var canConnect: Bool {
        if companion.isPairing { return false }
        switch source {
        case .sync:
            return !syncAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .screenSharing:
            let hasHost = !vncAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard hasHost else { return false }
            switch vncAuthMode {
            case .macAccount:
                return !vncUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !vncPassword.isEmpty
            case .vncPassword:
                return !vncPassword.isEmpty
            case .none:
                return true
            }
        case .companion:
            return !companionAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && code.count == 6
        }
    }

    var body: some View {
        NavigationStack {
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
                        if !nearbyScreenSharing.isEmpty { nearbyScreenSharingList } else { screenSharingHint }
                    }
                    addressCard
                    if let message = error ?? companion.lastError {
                        ControlNotice(message: ControlDesign.companionMessage(message))
                            .accessibilityIdentifier("control.pairingError")
                    }
                    editionsCard
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(.horizontal, ControlDesign.gutter).padding(.top, ControlDesign.gap).padding(.bottom, ControlDesign.section)
                .frame(maxWidth: .infinity)
                .animation(.smooth, value: source)
                .animation(.smooth, value: canConnect)
            }
            .scrollDismissesKeyboard(.interactively)
            .background { ControlBackground() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if canConnect && field == nil { connectBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            .disabled(companion.isPairing)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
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
                        Image(systemName: "questionmark.circle")
                            .font(.body.weight(.medium))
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
                    }
                    .foregroundStyle(ControlDesign.ink)
                    .padding(ControlDesign.inset).controlGlass(emphasis: .control).padding(ControlDesign.inset)
                }
            }
        }
        .tint(ControlDesign.accent)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(companion.isPairing)
        .onDisappear { pairingTask?.cancel() }
        .onChange(of: source) { _, _ in error = nil; companion.cancelConnectionAttempt() }
        .onAppear {
            if !companionEnabled && source == .companion { source = .sync }
            screenSharing.refresh()
        }
        .sheet(isPresented: $showsGuide) {
            ControlGuideView(initialTopic: .setup)
                .presentationSizing(.page)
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
        HStack(spacing: ControlDesign.gap) {
            ForEach(availableSources) { option in
                ControlSourceTile(source: option, isSelected: source == option) { source = option }
            }
        }
        .accessibilityIdentifier("control.source")
    }

    private var modeComparisonHelper: some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            Button {
                AppHaptics.selection()
                withAnimation(.snappy(duration: 0.24)) {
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
                .padding(.vertical, 10)
                .contentShape(Rectangle())
                .controlGlass(radius: ControlDesign.innerRadius, interactive: true)
            }
            .buttonStyle(.plain)

            if showsModeComparison {
                ControlConnectionComparisonCard(
                    onSelectSync: {
                        withAnimation(.smooth) {
                            source = .sync
                            showsModeComparison = false
                        }
                    },
                    onSelectScreenSharing: {
                        withAnimation(.smooth) {
                            source = .screenSharing
                            showsModeComparison = false
                        }
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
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
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            HStack(alignment: .top, spacing: ControlDesign.stack) {
                Image(systemName: "display")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ControlDesign.secondary)
                    .frame(width: 28, height: 28)
                    .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Nothing to install on your Mac")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ControlDesign.ink)
                    Text("Turn on macOS Screen Sharing once, then connect over Wi-Fi, Tailscale, or SSH.")
                        .font(.footnote)
                        .foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button {
                AppHaptics.selection()
                withAnimation(.snappy(duration: 0.22)) {
                    showsScreenSharingSteps.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(showsScreenSharingSteps ? "Hide Mac setup steps" : "Show 3-step Mac setup")
                        .font(.footnote.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(showsScreenSharingSteps ? 90 : 0))
                }
                .foregroundStyle(ControlDesign.ink)
                .padding(.leading, 40)
            }
            .buttonStyle(.plain)

            if showsScreenSharingSteps {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. On your Mac, open System Settings → General → Sharing.")
                    Text("2. Turn on Screen Sharing (click ⓘ to verify your user is allowed).")
                    Text("3. Return here — your Mac appears above on Wi-Fi, or enter its Tailscale IP below.")
                }
                .font(.footnote)
                .foregroundStyle(ControlDesign.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 40)
                .transition(.opacity.combined(with: .move(edge: .top)))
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
            }
            .padding(.leading, ControlDesign.inset)
            ForEach(nearbyScreenSharing) { discovered in
                Button {
                    AppHaptics.selection()
                    vncAddress = discovered.port == 5900 ? discovered.connectHost : "\(discovered.connectHost):\(discovered.port)"
                    vncName = discovered.displayName
                    vncBonjourServiceName = discovered.displayName
                    error = nil
                    field = vncAuthMode == .macAccount ? .vncUsername : .vncPassword
                } label: {
                    HStack(spacing: ControlDesign.stack) {
                        Image(systemName: "display")
                            .font(.system(size: 17, weight: .medium)).foregroundStyle(ControlDesign.ink)
                            .frame(width: ControlDesign.tile, height: ControlDesign.tile)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(discovered.displayName).font(.headline).foregroundStyle(ControlDesign.ink).lineLimit(1)
                            ControlMono(text: "Screen Sharing · \(discovered.connectHost)", size: 9)
                        }
                        Spacer(minLength: ControlDesign.gap)
                        Image(systemName: "arrow.down.left").font(.footnote.weight(.bold))
                            .foregroundStyle(ControlDesign.ink)
                            .frame(width: ControlDesign.smallButtonHeight, height: ControlDesign.smallButtonHeight)
                            .controlGlass(radius: ControlDesign.smallButtonHeight / 2, emphasis: .control)
                    }
                    .padding(ControlDesign.inset)
                    .contentShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
                    .controlGlass(interactive: true)
                }
                .buttonStyle(ControlPressStyle())
            }
        }
    }

    private var addressCard: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            ControlMono(text: addressCardHeading)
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
                            field = vncAuthMode == .macAccount ? .vncUsername : (vncAuthMode == .vncPassword ? .vncPassword : nil)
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
            .submitLabel(source == .sync ? .go : .next)
            .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
            .overlay {
                RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)
                    .strokeBorder(ControlDesign.ink.opacity(field == .address ? 0.45 : 0), lineWidth: 1)
            }

            if source == .screenSharing {
                TextField("Display name (optional)", text: $vncName, prompt: Text("Studio Mac"))
                    .focused($field, equals: .vncName)
                    .submitLabel(.next)
                    .onSubmit { field = vncAuthMode == .macAccount ? .vncUsername : .vncPassword }
                    .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)

                Picker("Authentication", selection: $vncAuthMode) {
                    Text("Mac Account").tag(RFBAuthMode.macAccount)
                    Text("VNC Password").tag(RFBAuthMode.vncPassword)
                    Text("None").tag(RFBAuthMode.none)
                }
                .pickerStyle(.segmented)

                Text(screenSharingAuthHint)
                    .font(.caption)
                    .foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if vncAuthMode == .macAccount {
                    TextField("Mac username", text: $vncUsername, prompt: Text(verbatim: "alex"))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.username)
                        .focused($field, equals: .vncUsername)
                        .submitLabel(.next)
                        .onSubmit { field = .vncPassword }
                        .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
                        .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                }

                if vncAuthMode != .none {
                    SecureField(
                        vncAuthMode == .macAccount ? "Mac account password" : "VNC password",
                        text: $vncPassword
                    )
                    .textContentType(.password)
                    .focused($field, equals: .vncPassword)
                    .submitLabel(.go)
                    .onSubmit(connect)
                    .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
                    .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)

                    Toggle("Save password in Keychain", isOn: $vncRememberPassword)
                        .toggleStyle(ControlSwitchStyle())
                }

                ControlRule()
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Connect over SSH tunnel", isOn: $useSSHTunnel)
                        .toggleStyle(ControlSwitchStyle())
                    Text("Optional — skip this on Wi-Fi or Tailscale. Only needed if port 5900 is blocked.")
                        .font(.caption)
                        .foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if useSSHTunnel {
                    TextField("SSH server host (or leave blank to use Mac address)", text: $sshHost, prompt: Text(verbatim: "mac.example.ts.net"))
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
                        .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)

                    HStack(spacing: ControlDesign.gap) {
                        TextField("SSH username", text: $sshUsername, prompt: Text(verbatim: "alex"))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)

                        TextField("Port", text: $sshPort, prompt: Text(verbatim: "22"))
                            .font(.system(.body, design: .monospaced))
                            .keyboardType(.numberPad)
                            .frame(width: 82)
                            .padding(.horizontal, ControlDesign.stack).frame(minHeight: ControlDesign.lineHeight)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                    }

                    Picker("SSH Auth", selection: $sshUseKeyAuth) {
                        Text("Ed25519 Key").tag(true)
                        Text("SSH Password").tag(false)
                    }
                    .pickerStyle(.segmented)

                    if sshUseKeyAuth {
                        Button {
                            UIPasteboard.general.string = SSHTunnelKeyStore.authorizedKeysLine()
                            AppHaptics.selection()
                            copiedSSHKey = true
                        } label: {
                            HStack(spacing: ControlDesign.gap) {
                                Image(systemName: copiedSSHKey ? "checkmark.circle.fill" : "key.fill")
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

                        Text("Paste into ~/.ssh/authorized_keys on your Mac and enable System Settings → General → Sharing → Remote Login.")
                            .font(.caption)
                            .foregroundStyle(ControlDesign.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        SecureField("SSH password", text: $sshPassword)
                            .textContentType(.password)
                            .padding(.horizontal, ControlDesign.inset).frame(minHeight: ControlDesign.lineHeight)
                            .controlGlass(radius: ControlDesign.innerRadius, emphasis: .control)
                    }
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

            if !canConnect {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption.weight(.semibold))
                    Text(missingFieldsPrompt)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(ControlDesign.secondary)
                .padding(.top, 2)
            }
        }
        .padding(ControlDesign.inset)
        .controlGlass()
    }

    private var screenSharingAuthHint: LocalizedStringKey {
        switch vncAuthMode {
        case .macAccount:
            "Default for macOS: enter your Mac’s short account username (run `whoami` in Mac Terminal if unsure) and regular Mac login password."
        case .vncPassword:
            "Only if you turned on “VNC viewers may control screen with password” in macOS Screen Sharing settings."
        case .none:
            "For hosts configured without authentication on a private network."
        }
    }

    private var missingFieldsPrompt: LocalizedStringKey {
        switch source {
        case .sync:
            "Scan your Mac’s QR code, tap a nearby Mac, or enter its address to connect."
        case .screenSharing:
            switch vncAuthMode {
            case .macAccount:
                "Enter your Mac’s address, short username, and login password to connect."
            case .vncPassword:
                "Enter your Mac’s address and VNC password to connect."
            case .none:
                "Enter your Mac’s address to connect."
            }
        case .companion:
            "Enter your Mac’s address and the 6-digit pairing code to pair."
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
            "Use the address in Vamp Sync’s menu bar panel: a local IP (192.168.x.x), Tailscale IP (100.x.y.z), or MagicDNS name. Port 9471 is added automatically."
        case .screenSharing:
            "Connects straight to macOS Screen Sharing (RFB port 5900 by default) using Mac authentication over your LAN, Tailscale, or an SSH tunnel. Passwords stay in Apple Keychain."
        case .companion:
            "Use the address and code shown in Vamp Companion. Its usual port is 9675."
        }
    }

    private var editionsCard: some View {
        ControlPromoCard(
            title: source == .screenSharing ? "Want H.264, Audio & Terminal Mode?" : "Need Vamp Sync?",
            detail: source == .screenSharing
                ? "Built-in Screen Sharing needs nothing on your Mac. Install Vamp Sync anytime for H.264/HEVC streaming, audio, single-app windows, and Terminal Mode."
                : "The free website edition adds keyboard and pointer control. The Mac App Store edition is View Only."
        )
    }

    /// Appears only once there is something to connect to; never a disabled slab.
    private var connectBar: some View {
        VStack(spacing: ControlDesign.gap) {
            ControlPrimaryButton(
                title: companion.isPairing ? "Pairing…" : (source == .companion ? "Pair Mac" : "Connect"),
                symbol: source == .companion ? "link" : "arrow.right",
                fillsWidth: false,
                action: connect
            )
            .accessibilityIdentifier("control.connect")
            ControlMono(
                text: source == .screenSharing
                    ? "Direct private RFB · no cloud relay"
                    : (source == .sync ? "Approve this device in Vamp Sync" : "Only pair with a Mac you recognize"),
                size: 8.5
            )
        }
        .padding(.vertical, ControlDesign.stack)
        .frame(maxWidth: .infinity)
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
                let effectiveSSHHost = sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? parsed.hostname
                    : sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveSSHUser = sshUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? vncUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                    : sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveSSHPort = UInt16(sshPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22
                tunnelConfig = SSHTunnelConfiguration(
                    enabled: true,
                    sshHost: effectiveSSHHost,
                    sshPort: effectiveSSHPort == 0 ? 22 : effectiveSSHPort,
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
                username: vncUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                authMode: vncAuthMode,
                remembersPassword: vncRememberPassword,
                bonjourServiceName: vncBonjourServiceName,
                sshTunnel: tunnelConfig
            )
            let saved = screenSharing.saveHost(host, password: vncPassword)
            if useSSHTunnel && !sshUseKeyAuth && !sshPassword.isEmpty {
                SSHTunnelKeyStore.saveSSHPassword(sshPassword, for: saved.id)
            }
            onConnectScreenSharing(saved, vncPassword)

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
                }
            }
            .foregroundStyle(ControlDesign.ink)
            .padding(ControlDesign.inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
            .controlGlass(interactive: true, emphasis: isSelected ? .control : .surface)
            .overlay {
                RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                    .strokeBorder(ControlDesign.ink.opacity(isSelected ? 0.55 : 0), lineWidth: 1.2)
            }
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel(Text(source.title))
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
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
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
