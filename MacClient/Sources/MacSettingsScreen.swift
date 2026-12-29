import SwiftUI
import AppKit
import ScreenSharingRFB
import SharedModels
import SharedUI
import Diagnostics
import UniformTypeIdentifiers

/// App settings window (⌘,): stream quality, behavior toggles, trusted hosts,
/// diagnostics, and Vamp Pro (store) or open-source release information (website).
/// Each tab is a grouped glass list over the Vamp backdrop.
struct MacSettingsScreen: View {
    @ObservedObject var environment: ClientAppEnvironment
    @StateObject private var trustedHostsVM: ClientTrustedHostsViewModel
    @StateObject private var diagnostics: ClientDiagnostics

    // Diagnostics tab: connection log + on-device "explain this log" + support bundle export.
    @State private var logItems: [EventLogItem] = []
    @State private var explainAvailable = false
    @State private var explaining = false
    @State private var explanation: String?
    @State private var explainEngine: LogExplainer.Engine?
    @State private var exportStatus: String?
    @State private var isExportingBundle = false
    @AppStorage(MacAppearanceTheme.storageKey) private var appearanceThemeRaw = MacAppearanceTheme.system.rawValue

    // Feature toggles share the same keys the iOS client uses, so a user's
    // preference is consistent across both apps' shared logic.
    @AppStorage(ClientFileTransferPreference.storageKey) private var fileTransferEnabled = true
    @AppStorage("client.clipboard.enabled") private var clipboardEnabled = true
    /// Vamp Assistant pairing is an experimental option for a future app, off by default.
    @AppStorage(MacExperiments.assistantKey) private var assistantEnabled = false
    @AppStorage(MacMenuBarPreference.storageKey) private var menuBarPreference = MacMenuBarPreference.disabledValue

    // Vamp Pro tab (store builds only).
    @ObservedObject var unlock: StreamingUnlockStore
    @ObservedObject var usage: DailyStreamingUsage
    @ObservedObject var ageGate: DeclaredAgeRangeGateModel
    @ObservedObject private var screenSharingLibrary: ScreenSharingLibraryViewModel
    private let screenSharing: MacScreenSharingSessionModel?
    @State private var showsPaywall = false
    @State private var editingScreenSharingHost: SavedScreenSharingHost?

    @MainActor
    init(
        environment: ClientAppEnvironment,
        usage: DailyStreamingUsage,
        unlock: StreamingUnlockStore,
        ageGate: DeclaredAgeRangeGateModel? = nil,
        screenSharing: MacScreenSharingSessionModel? = nil
    ) {
        self.environment = environment
        self.usage = usage
        self.unlock = unlock
        self.ageGate = ageGate ?? DeclaredAgeRangeGateModel(isStoreDistribution: false)
        self.screenSharing = screenSharing
        self._screenSharingLibrary = ObservedObject(wrappedValue: screenSharing?.library ?? ScreenSharingLibraryViewModel())
        _diagnostics = StateObject(wrappedValue: ClientDiagnostics(environment: environment))
        _trustedHostsVM = StateObject(wrappedValue: ClientTrustedHostsViewModel(
            peerStore: environment.trustedPeerStore
        ))
    }

    var body: some View {
        Group {
            if ageGate.isGateActive {
                VStack(spacing: 12) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(ageGate.isPendingInitialCheck ? "Completing age check…" : "Settings unavailable")
                        .font(.headline)
                    Text(ageGate.isPendingInitialCheck
                         ? "Please finish the initial check in the main Vamp Control window."
                         : "Access to Vamp Control settings is restricted on this device.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
                .frame(width: 560, height: 320)
                .background(MacBrand.pageBackdrop)
            } else {
                TabView {
                    generalTab
                        .tabItem { Label("General", systemImage: "gearshape") }
                    trustedHostsTab
                        .tabItem { Label("Trusted Hosts", systemImage: "checkmark.shield") }
                    diagnosticsTab
                        .tabItem { Label("Diagnostics", systemImage: "stethoscope") }
                    if StreamingUnlockStore.isEnforced {
                        proTab
                            .tabItem { Label("Vamp Pro", systemImage: "sparkles") }
                    } else {
                        openSourceTab
                            .tabItem { Label("Open Source", systemImage: "checkmark.seal") }
                    }
                }
                // Sized to the tallest tab; each tab scrolls rather than clipping.
                .frame(width: 560, height: 600)
            }
        }
        .preferredColorScheme(MacAppearanceTheme(rawValue: appearanceThemeRaw)?.preferredColorScheme)
        .sheet(item: $editingScreenSharingHost) { saved in
            if let screenSharing {
                MacScreenSharingConnectSheet(
                    model: screenSharing,
                    editingHost: saved,
                    allowsNewSession: { true },
                    onSessionBlocked: {}
                )
            }
        }
        .onAppear {
            let sanitized = MacStreamingQualityPolicy.sanitizedPreset(
                environment.preferredQualityPreset,
                supportsUltra: environment.isUltraQualityEntitled
            )
            if sanitized != environment.preferredQualityPreset {
                environment.preferredQualityPreset = sanitized
            }
        }
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content() }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(MacBrand.pageBackdrop)
    }

    // MARK: - General

    private var qualitySelectionBinding: Binding<StreamQualityPreset> {
        Binding(
            get: {
                MacStreamingQualityPolicy.sanitizedPreset(
                    environment.preferredQualityPreset,
                    supportsUltra: environment.isUltraQualityEntitled
                )
            },
            set: { newValue in
                environment.preferredQualityPreset = MacStreamingQualityPolicy.sanitizedPreset(
                    newValue,
                    supportsUltra: environment.isUltraQualityEntitled
                )
            }
        )
    }

    private var generalTab: some View {
        page {
            MacSettingsGroup(title: "Appearance") {
                MacSettingsRow(title: "Theme", detail: "Paper uses warm archival light surfaces", systemImage: "paintpalette") {
                    Picker("Theme", selection: $appearanceThemeRaw) {
                        ForEach(MacAppearanceTheme.allCases) { theme in
                            Text(theme.title).tag(theme.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }

            MacSettingsGroup(title: "Streaming") {
                MacSettingsRow(title: "Default stream quality", detail: "Used for new Macs; customizable per Mac inside a session", systemImage: "dial.high") {
                    Picker("Stream quality", selection: qualitySelectionBinding) {
                        Text("Performance · 30 fps").tag(StreamQualityPreset.performance)
                        Text("Balanced · 30 fps").tag(StreamQualityPreset.balanced)
                        Text("Quality · 4K, 60 fps").tag(StreamQualityPreset.quality)
                        if environment.isUltraQualityEntitled {
                            Text("Ultra · native, 60 fps").tag(StreamQualityPreset.ultra)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                if let message = environment.ultraQualityAvailabilityMessage {
                    MacSettingsDivider()
                    MacSettingsNote(text: message)
                }
            }

            MacSettingsGroup(title: "During sessions",
                             footer: "The session toolbar is always available in the window. The menu bar item shows the connection and can end the session.") {
                toggleRow("Show connection stats", systemImage: "waveform.path.ecg", isOn: $environment.showsStatsOverlay)
                if MacDistributionPolicy.allowsRemoteChanges {
                    MacSettingsDivider()
                    toggleRow("View only", detail: "Don’t send mouse or keyboard", systemImage: "eye", isOn: $environment.prefersViewOnly)
                }
                MacSettingsDivider()
                toggleRow("Low power mode", detail: "Reduce the refresh rate", systemImage: "leaf", isOn: $environment.lowPowerModeEnabled)
                MacSettingsDivider()
                toggleRow("Menu bar item", detail: "Shows the connection and can end the session",
                          systemImage: "menubar.arrow.up.rectangle", isOn: menuBarItemEnabled)
            }

            // App Store edition is View Only: file transfer and clipboard sync are website-edition features.
            if MacDistributionPolicy.allowsRemoteChanges {
                MacSettingsGroup(title: "Features",
                                 footer: "File transfer sends files to and receives files from the connected Mac. Clipboard sharing is manual: use Send Clipboard or Fetch Clipboard in the session tools.") {
                    toggleRow("File transfer", systemImage: "arrow.up.arrow.down.circle", isOn: $fileTransferEnabled)
                    MacSettingsDivider()
                    toggleRow("Clipboard sync", systemImage: "doc.on.clipboard", isOn: $clipboardEnabled)
                }
            }

            #if !VAMP_APP_STORE
            MacSettingsGroup(title: "Experimental",
                             footer: "Early features for a future app. Off by default.") {
                toggleRow("Vamp Assistant", detail: "Pair a Mac running Vamp Assistant from its own tab",
                          systemImage: "flask", isOn: $assistantEnabled)
            }
            #endif

            MacSettingsGroup(title: "This Mac",
                             footer: "Your private key stays on this Mac. Your public identity and fingerprint are shared with hosts so they can verify a connection.") {
                MacSettingsRow(title: "Appears to hosts as", systemImage: "desktopcomputer") {
                    Text(environment.clientIdentity.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                MacSettingsDivider()
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Key fingerprint", systemImage: "key")
                            .font(.system(size: 13))
                            .labelStyle(MacSettingsLabelStyle())
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(environment.clientIdentity.publicKeyFingerprint, forType: .string)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
                        .accessibilityLabel("Copy key fingerprint")
                    }
                    MacFingerprintChunks(fingerprint: environment.clientIdentity.publicKeyFingerprint)
                        .accessibilityLabel("Key fingerprint")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
    }

    private func toggleRow(_ title: String, detail: String? = nil, systemImage: String, isOn: Binding<Bool>) -> some View {
        MacSettingsRow(title: title, detail: detail, systemImage: systemImage) {
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private var menuBarItemEnabled: Binding<Bool> {
        Binding(
            get: { MacMenuBarPreference.isEnabled(menuBarPreference) },
            set: { menuBarPreference = MacMenuBarPreference.storedValue(enabled: $0) }
        )
    }

    // MARK: - Trusted hosts

    private var trustedHostsTab: some View {
        page {
            MacTrustedMacsList(
                model: trustedHostsVM,
                deviceFingerprint: environment.clientIdentity.publicKeyFingerprint,
                signIns: screenSharingLibrary.savedHosts,
                onEditSignIn: { saved in
                    editingScreenSharingHost = saved
                },
                onForgetSignIn: { saved in
                    screenSharingLibrary.forgetHost(saved.id)
                }
            )
        }
    }

    // MARK: - Diagnostics

    private var diagnosticsTab: some View {
        page {
            if explainAvailable {
                MacSettingsGroup(title: "AI help",
                                 footer: explainEngine.map { "Answered by \($0.label) · your log isn’t stored or shared." }
                                    ?? "Runs privately — on-device or via Apple Private Cloud Compute; your log isn’t stored or shared.") {
                    VStack(alignment: .leading, spacing: 10) {
                        if let explanation {
                            Text(explanation)
                                .font(.callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Analyze again") { Task { await explain() } }
                                .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                                .disabled(explaining)
                        } else {
                            Button {
                                Task { await explain() }
                            } label: {
                                Label(explaining ? "Analyzing…" : "Explain this log", systemImage: "sparkles")
                            }
                            .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                            .disabled(explaining || logItems.isEmpty)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            MacSettingsGroup(title: "Check my Macs",
                             footer: "Tries the ports a connection uses, then hangs up. No session starts.") {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(diagnostics.checks) { check in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: check.result.isGood ? "checkmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(check.result.isGood ? .green : .orange)
                                .frame(width: 18)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "\(check.name) · \(check.result.title)").font(.callout.weight(.semibold))
                                Text(verbatim: check.address).font(MacBrand.mono(11, weight: .regular)).foregroundStyle(.secondary)
                                Text(verbatim: check.result.advice).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Button {
                        Task { await diagnostics.checkMacs(); await reloadLog() }
                    } label: {
                        Label(diagnostics.isChecking ? "Checking…" : "Check Now", systemImage: "stethoscope")
                    }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                    .disabled(diagnostics.isChecking)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            MacSettingsGroup(title: "Support bundle",
                             footer: "Includes the names and addresses of your Macs, app versions, recent steps and errors. Never passwords, keys, clipboard or anything you type.") {
                HStack(spacing: 12) {
                    Button {
                        exportSupportBundle()
                    } label: {
                        Label(isExportingBundle ? "Exporting…" : "Export Support Bundle…", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                    .disabled(isExportingBundle)
                    if let exportStatus {
                        Text(exportStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(14)
            }
            MacSettingsGroup(title: "Connection log") {
                VStack(alignment: .leading, spacing: 4) {
                    if logItems.isEmpty {
                        Text("No events yet — connect to a Mac, then reopen this.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(logItems.reversed()) { item in
                            HStack(alignment: .top, spacing: 6) {
                                Text(item.severity.rawValue.uppercased())
                                    .font(MacBrand.mono(9, weight: .bold))
                                    .foregroundStyle(logColor(item.severity))
                                    .frame(width: 44, alignment: .leading)
                                Text("\(item.category): \(item.message)")
                                    .font(MacBrand.mono(11, weight: .regular))
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task { await reloadLog() }
    }

    private func reloadLog() async {
        logItems = await environment.eventLogStore.recentItems(limit: 500)
        explainAvailable = LogExplainer.availability.isAvailable
    }

    private func exportSupportBundle() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "vamp-control-support-bundle.json"
        panel.title = "Export Support Bundle"
        panel.begin { response in
            guard response == .OK, let destinationURL = panel.url else { return }
            isExportingBundle = true
            exportStatus = nil
            Task {
                do {
                    let report = try await diagnostics.report()
                    defer { try? FileManager.default.removeItem(at: report) }
                    let data = try Data(contentsOf: report)
                    try await Task.detached(priority: .userInitiated) {
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                    exportStatus = "Exported"
                } catch {
                    exportStatus = "Export failed: \(error.localizedDescription)"
                }
                isExportingBundle = false
            }
        }
    }

    private func explain() async {
        explaining = true
        explanation = nil
        let result = await LogExplainer.explain(logItems)
        explanation = result?.text ?? "Couldn’t analyze the log right now — try again in a moment."
        explainEngine = result?.engine
        explaining = false
    }

    private func logColor(_ s: EventSeverity) -> Color {
        switch s {
        case .error: return MacBrand.crimsonText
        case .warning: return .orange
        case .info, .debug: return .secondary
        }
    }

    // MARK: - Vamp Pro (store distribution)

    private var proTab: some View {
        page {
            VStack(spacing: 14) {
                MacMarkTile(size: 64, arc: .control, badge: unlock.isEffectivelyUnlocked ? "checkmark" : "sparkles")
                    .padding(.bottom, 4)
                MacMetaLabel(text: "Vamp Pro")
                Text(unlock.isEffectivelyUnlocked ? "Vamp Pro is unlocked" : "Stream without the daily limit")
                    .font(.system(size: 20, weight: .bold))
                    .multilineTextAlignment(.center)
                Text(unlock.isEffectivelyUnlocked
                     ? "Vamp Control streams without a daily limit on this Mac."
                     : "Vamp Control streams for 15 minutes a day for free. Vamp Pro is a one-time purchase that removes the limit. No subscription.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
                if !unlock.isEffectivelyUnlocked {
                    MacUsageMeter(usage: usage)
                        .frame(maxWidth: 340)
                    Button("View Vamp Pro…") { showsPaywall = true }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .primary, large: true))
                }
                Button("Restore Purchase") { Task { await unlock.restore() } }
                    .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
                    .disabled(unlock.isLoading)
                // The result used to be shown only inside the paywall sheet, which this button
                // never opens, so restoring looked like it did nothing.
                if let result = unlock.purchaseNotice ?? unlock.purchaseError {
                    Text(result)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                HStack(spacing: 4) {
                    Link("Privacy Policy", destination: VampProductLinks.privacy)
                    Link("Help & Feedback", destination: VampProductLinks.support)
                }
                .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .macCard(radius: 20)
        }
        .task {
            if unlock.product == nil { await unlock.refresh() }
        }
        .sheet(isPresented: $showsPaywall) {
            MacStreamingPaywallView(unlock: unlock, usage: usage, onDismiss: { showsPaywall = false })
        }
    }

    // MARK: - Open-source distribution

    private var openSourceTab: some View {
        page {
            VStack(spacing: 14) {
                MacMarkTile(size: 64, arc: .control, badge: "checkmark")
                    .padding(.bottom, 4)
                MacMetaLabel(text: "Open source")
                Text("All features included.")
                    .font(.system(size: 20, weight: .bold))
                Text("Vamp Control includes unlimited streaming and every quality preset supported by this Mac. There are no subscriptions or in-app purchases.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
                VStack(spacing: 2) {
                    Link("Source, licenses, and release integrity",
                         destination: URL(string: "https://github.com/Mesutcydev/vamp-suite")!)
                    Link("Privacy Policy", destination: VampProductLinks.privacy)
                    Link("Help & Feedback", destination: VampProductLinks.support)
                }
                .buttonStyle(MacCapsuleButtonStyle(kind: .quiet))
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .macCard(radius: 20)
        }
    }
}

// MARK: - Shared settings pieces

/// `MONO TITLE` over one glass panel of rows, with optional fine print beneath.
struct MacSettingsGroup<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MacMetaLabel(text: title)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .macCard(radius: 14)
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// Title and optional detail on the left, one control on the right, 44 pt minimum.
struct MacSettingsRow<Trailing: View>: View {
    let title: String
    var detail: String?
    var systemImage: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
    }
}

struct MacSettingsDivider: View {
    var body: some View {
        Divider().opacity(0.6).padding(.leading, 14)
    }
}

struct MacSettingsNote: View {
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MacSettingsLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.icon.foregroundStyle(.secondary).frame(width: 18)
            configuration.title
        }
    }
}

/// Free minutes left today, as a glass meter.
struct MacUsageMeter: View {
    @ObservedObject var usage: DailyStreamingUsage

    var body: some View {
        let limit = DailyStreamingUsage.dailyLimitSeconds
        let minutesUsed = Int(usage.secondsUsedToday / 60)
        let minutesLeft = max(0, Int(limit / 60) - minutesUsed)
        let fraction = min(usage.secondsUsedToday / limit, 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                MacMetaLabel(text: "Today")
                Spacer()
                Text("\(min(minutesUsed, Int(limit / 60))) / \(Int(limit / 60)) min")
                    .font(MacBrand.mono(11.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.primary.opacity(0.55))
                        .frame(width: max(6, proxy.size.width * fraction))
                }
            }
            .frame(height: 6)
            HStack(spacing: 6) {
                MacStatusDot(tone: minutesLeft == 0 ? .attention : .live)
                Text(minutesLeft == 0 ? "Daily limit reached. Resets at midnight." : "\(minutesLeft) free minutes left today")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .macCard(radius: 12)
        .accessibilityElement(children: .combine)
    }
}

/// Every Mac this one trusts, drawn the way Vamp Control draws it on iPhone: this Mac on top
/// and a line down to each of the others. A solid line is a pairing by fingerprint, a dotted
/// one is only a saved sign-in. Click a Mac for its code and the way to undo it.
struct MacTrustedMacsList: View {
    @ObservedObject var model: ClientTrustedHostsViewModel
    let deviceFingerprint: String
    /// Store screenshots show fictional Macs here.
    var samplePeers: [TrustedPeer]?
    var signIns: [SavedScreenSharingHost] = []
    var onEditSignIn: (SavedScreenSharingHost) -> Void = { _ in }
    var onForgetSignIn: (SavedScreenSharingHost) -> Void = { _ in }

    @ObservedObject private var thumbnails = MacHostThumbnails.shared
    @State private var openEntry: String?
    @State private var pendingForget: Entry?

    private struct Entry: Identifiable {
        let id: String
        let name: String
        let meta: String
        var hostID: UUID?
        /// False when only a sign-in is saved, so the line to it is dotted.
        var isKeyed = true
        /// A fingerprint, or an address.
        let detail: String
        var edit: (() -> Void)?
        var warning = ""
        var forget: (() -> Void)?
    }

    private static let deviceID = "this-mac"

    private var entries: [Entry] {
        let paired = (samplePeers ?? model.trustedHosts).map { peer in
            Entry(id: "sync-\(peer.id)", name: peer.displayName,
                  meta: Self.meta("Vamp Sync", lastUsed: peer.lastSeenAt ?? peer.trustedAt),
                  hostID: peer.id, detail: peer.fingerprint,
                  warning: "This Mac will ask for approval again the next time you connect.",
                  forget: { Task { await model.forget(peer) } })
        }
        let saved = signIns.map { host in
            Entry(id: "screen-\(host.id)", name: host.displayName,
                  meta: Self.meta(host.usesSSHTunnel ? "Screen Sharing · SSH" : "Screen Sharing", lastUsed: host.lastConnected),
                  hostID: host.id, isKeyed: false,
                  detail: ["\(host.hostname):\(host.port)", host.username].filter { !$0.isEmpty }.joined(separator: "\n"),
                  edit: { onEditSignIn(host) },
                  warning: "This removes the saved Mac and any password stored for it in your Keychain.",
                  forget: { onForgetSignIn(host) })
        }
        return paired + saved
    }

    private static func meta(_ source: String, lastUsed: Date?) -> String {
        guard let lastUsed else { return source }
        return "\(source) · \(lastUsed.formatted(.relative(presentation: .named)))"
    }

    var body: some View {
        let macs = entries
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                deviceRow
                if macs.isEmpty {
                    emptyRow
                } else {
                    ForEach(Array(macs.enumerated()), id: \.element.id) { index, entry in
                        macRow(entry, isLast: index == macs.count - 1)
                    }
                }
            }
            .padding(20)
            .macCard(radius: 18)
            if !macs.isEmpty {
                Text(macs.contains(where: \.isKeyed) && macs.contains(where: { !$0.isKeyed })
                     ? "Solid line: paired by fingerprint. Dotted line: saved sign-in only. Click a Mac for details or to forget it."
                     : "Click a Mac for details or to forget it.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            if let error = model.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    MacStatusDot(tone: .attention)
                    Text(error).font(.callout)
                }
            }
        }
        .animation(MacBrand.motion(.snappy(duration: 0.28)), value: openEntry)
        .task { await model.refresh() }
        .confirmationDialog(
            "Forget \(pendingForget?.name ?? "this Mac")?",
            isPresented: Binding(get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }),
            presenting: pendingForget
        ) { entry in
            Button("Forget", role: .destructive) { entry.forget?() }
        } message: { entry in
            Text(entry.warning)
        }
    }

    // MARK: Rows

    private var deviceRow: some View {
        let entry = Entry(id: Self.deviceID, name: "This Mac",
                          meta: "\(deviceFingerprint.prefix(8)) … \(deviceFingerprint.suffix(8))", detail: deviceFingerprint)
        return VStack(alignment: .leading, spacing: 0) {
            rowButton(entry) {
                // The name starts where the other Macs' screens do.
                HStack(spacing: MacTrustLine.trunkWidth - MacTrustDrawing.device.width) {
                    MacTrustDrawing(size: MacTrustDrawing.device, isThisMac: true)
                    rowText(entry)
                }
            }
            if openEntry == entry.id {
                drawer(entry, note: "A Mac shows this fingerprint when it asks to approve this one. Approve only when they match.")
                    .padding(.leading, MacTrustLine.trunkWidth)
            }
        }
        .padding(.bottom, 12)
        .background(alignment: .topLeading) {
            MacTrustLine(start: MacTrustDrawing.device.height + MacTrustDrawing.standHeight, elbow: nil)
                .stroke(MacTrustDrawing.ink, style: MacTrustLine.solid)
        }
    }

    private func macRow(_ entry: Entry, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            rowButton(entry) {
                HStack(spacing: 14) {
                    MacTrustDrawing(size: MacTrustDrawing.screen, image: entry.hostID.flatMap { thumbnails.images[$0] })
                    rowText(entry)
                }
            }
            .contextMenu {
                Section(entry.name) {
                    Button { copy(entry) } label: {
                        Label(entry.isKeyed ? "Copy Fingerprint" : "Copy Address", systemImage: "doc.on.doc")
                    }
                    if let edit = entry.edit {
                        Button(action: edit) { Label("Edit Connection…", systemImage: "pencil") }
                    }
                }
                .macMenuIcons()
                Section {
                    Button(role: .destructive) { pendingForget = entry } label: {
                        Label("Forget This Mac…", systemImage: "trash")
                    }
                }
                .macMenuIcons()
            }
            if openEntry == entry.id { drawer(entry) }
        }
        .padding(.leading, MacTrustLine.trunkWidth)
        .padding(.vertical, 12)
        .background(alignment: .topLeading) {
            // Trunk and turn meet at the bend and never run on top of each other, which would show.
            let turn = 12 + MacTrustDrawing.screen.height / 2
            let bend = turn - MacTrustLine.radius
            ZStack {
                if !isLast {
                    MacTrustLine(start: entry.isKeyed ? bend : 0, elbow: nil).stroke(MacTrustDrawing.ink, style: MacTrustLine.solid)
                }
                MacTrustLine(start: entry.isKeyed || isLast ? 0 : bend, elbow: turn)
                    .stroke(MacTrustDrawing.ink, style: entry.isKeyed ? MacTrustLine.solid : MacTrustLine.dotted)
            }
        }
    }

    private func rowButton<Label: View>(_ entry: Entry, @ViewBuilder label: () -> Label) -> some View {
        let isOpen = openEntry == entry.id
        return Button {
            openEntry = isOpen ? nil : entry.id
        } label: {
            HStack(spacing: 10) {
                label()
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                    .padding(.trailing, 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(entry.name), \(entry.meta)")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isButton)
    }

    private func rowText(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.name)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(entry.meta)
                .font(MacBrand.mono(11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// What a click opens: the full code or address, then copy, edit and forget.
    private func drawer(_ entry: Entry, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if entry.isKeyed {
                MacFingerprintChunks(fingerprint: entry.detail)
            } else {
                Text(entry.detail)
                    .font(MacBrand.mono(12))
                    .textSelection(.enabled)
            }
            if let note {
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button { copy(entry) } label: { Label("Copy", systemImage: "doc.on.doc") }
                if let edit = entry.edit {
                    Button(action: edit) { Label("Edit…", systemImage: "pencil") }
                }
                Spacer(minLength: 0)
                if entry.forget != nil {
                    Button("Forget…") { pendingForget = entry }
                        .buttonStyle(MacCapsuleButtonStyle(kind: .end))
                        .accessibilityLabel("Forget \(entry.name)")
                }
            }
            .buttonStyle(MacCapsuleButtonStyle(kind: .glass))
        }
        .padding(14)
        .frame(maxWidth: 520, alignment: .leading)
        .macCard(radius: 14)
        .padding(.top, 12)
        .transition(.opacity)
    }

    /// No Mac yet: the same drawing, with the other Mac still an outline.
    private var emptyRow: some View {
        HStack(alignment: .top, spacing: 14) {
            MacTrustDrawing(size: MacTrustDrawing.screen, isPlaceholder: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("No trusted Macs yet")
                    .font(.system(size: 15, weight: .semibold))
                Text("Connect to a Mac and compare fingerprints once. It appears here, and you can forget it at any time.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 6)
        }
        .padding(.leading, MacTrustLine.trunkWidth)
        .padding(.vertical, 12)
        .background(alignment: .topLeading) {
            MacTrustLine(start: 0, elbow: 12 + MacTrustDrawing.screen.height / 2)
                .stroke(Color.secondary, style: MacTrustLine.dotted)
        }
    }

    private func copy(_ entry: Entry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.detail, forType: .string)
        MacBrand.announce("Copied")
    }
}

/// The line from this Mac to another: straight down the trunk, then a rounded turn to its screen.
private struct MacTrustLine: Shape {
    /// Where the trunk runs, under the stand of the top drawing.
    static var trunkX: CGFloat { MacTrustDrawing.device.width / 2 }
    static let trunkWidth: CGFloat = 76
    static let radius: CGFloat = 12
    static let solid = StrokeStyle(lineWidth: 1.5)
    static let dotted = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1, 5])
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
        path.addLine(to: CGPoint(x: Self.trunkX, y: elbow - Self.radius))
        path.addQuadCurve(to: CGPoint(x: Self.trunkX + Self.radius, y: elbow), control: CGPoint(x: Self.trunkX, y: elbow))
        path.addLine(to: CGPoint(x: Self.trunkWidth, y: elbow))
        return path
    }
}

/// A Mac in outline: the Vamp mark for this one, and for another the last picture from this
/// run, or hatching when there is none.
private struct MacTrustDrawing: View {
    static let device = CGSize(width: 60, height: 40)
    static let screen = CGSize(width: 96, height: 60)
    static let standHeight: CGFloat = 7.5
    static let ink = Color.primary.opacity(0.75)
    let size: CGSize
    var image: NSImage?
    var isThisMac = false
    var isPlaceholder = false

    var body: some View {
        let frame = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let line = isPlaceholder ? Color.secondary : Self.ink
        VStack(spacing: 0) {
            ZStack {
                Color.primary.opacity(0.06)
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else if isThisMac {
                    MacVampMark().frame(width: 34, height: 34)
                } else if !isPlaceholder {
                    Canvas { context, size in
                        var hatch = Path()
                        for x in stride(from: -size.height, through: size.width, by: 6) {
                            hatch.move(to: CGPoint(x: x, y: size.height))
                            hatch.addLine(to: CGPoint(x: x + size.height, y: 0))
                        }
                        context.stroke(hatch, with: .color(.primary.opacity(0.2)), lineWidth: 0.8)
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(frame)
            .overlay { frame.strokeBorder(line, style: StrokeStyle(lineWidth: 1.5, dash: isPlaceholder ? [4, 3] : [])) }
            Rectangle().fill(line).frame(width: 1.5, height: 6)
            Capsule().fill(line).frame(width: size.width / 3, height: 1.5)
        }
        .accessibilityHidden(true)
    }
}
