import SwiftUI
import CoreImage
import ScreenSharingRFB
import SharedModels
import SharedProtocol
import SharedUtilities

/// Home reads like a short terminal session on clear glass: `vamp status`, the live
/// session as a little live preview of the Mac, then `ls macs`. Every row is a button.
/// Sync, built-in Mac Screen Sharing, and Companion stay separate protocols; their rows share one library.
struct ControlHomeView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let environment: ClientAppEnvironment
    @ObservedObject var appLock: AppLockService
    @ObservedObject private var hosts: HostsListViewModel
    @ObservedObject private var coordinator: ClientSessionCoordinator
    /// Shared with the Trusted and Settings tabs, so they are owned by RootTabView.
    @ObservedObject var companion: BeetCodeRemoteSessionViewModel
    @ObservedObject var screenSharing: ScreenSharingLibraryViewModel
    @StateObject private var renderer: VideoRendererViewModel
    @StateObject private var stats: SessionStatsViewModel
    @StateObject private var appStream: AppStreamViewModel
    @StateObject private var pictureInPicture = RemotePictureInPictureController()
    @AppStorage(PictureInPicturePreferences.autoStartKey) private var autoStartPiP = true
    @State private var pipQualityTask: Task<Void, Never>?
    /// Free 15-minute daily allowance and the Pro unlock that removes it.
    @ObservedObject var usage: DailyStreamingUsage
    @ObservedObject var unlock: StreamingUnlockStore
    let isTabVisible: Bool
    @ObservedObject private var thumbnails = ControlHostThumbnails.shared
    @ObservedObject private var appShelf = ControlAppShelf.shared
    @AppStorage(AppStreamAppShortlists.recentsKey) private var recentApps = "[]"
    @ObservedObject private var deepLinkRouter = ControlDeepLinkRouter.shared
    @State private var showsPaywall = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Set when leaving the app browser for the desktop, so the desktop view asks the host for its display back.
    @State private var restoresDesktop = false
    /// Real desktop state captured before opening the app browser (protects against older hosts
    /// that replace `displayLayout` with a synthetic window descriptor while streaming an app).
    @State private var savedDesktopDisplayID: String?
    @State private var savedDesktopLayout: DisplayLayout?
    @State private var showsAddMac = false
    /// Preferred tab when opening Add a Mac (e.g. from Screen Sharing checklist CTA).
    @State private var preferredAddMacSource: ControlMacSource? = nil
    /// Add a Mac as the right page of an open Duo, beside the list, instead of a sheet across the crease.
    @State private var addsMacOnPage = false
    /// First-launch walkthrough and contextual guide sheets.
    @AppStorage(ControlGuidanceKeys.onboardingCompleted) private var onboardingCompleted = false
    @AppStorage(ControlGuidanceKeys.checklistDismissed) private var checklistDismissed = false
    @State private var showsOnboarding = false
    @State private var guideTopic: ControlGuideTopic?
    /// Set once a session has used the half-folded deck, so the fold tip stops explaining it.
    @AppStorage("control.duo.deckLearned") private var deckLearned = false
    @State private var destination: SessionDestination?
    @State private var connectingHost: DiscoveredHostRow?
    @State private var isRefreshing = false
    @State private var connectionTask: Task<Void, Never>?
    @State private var notice: String?
    @State private var pendingForget: BeetCodeRemoteSessionViewModel.SavedAssistant?
    @State private var pendingForgetScreenSharing: SavedScreenSharingHost?
    @State private var activeScreenSharing: ActiveScreenSharingSession?
    @State private var pendingPostConnectShortcut: ShortcutAction?
    /// Set when the next session was started from one of a Mac's apps.
    @State private var startsWithApps = false
    @State private var postConnectTask: Task<Void, Never>?
    @State private var pendingDeepLinkConfirmation: ControlDeepLinkRouter.Request?
    @State private var showsDeepLinkConfirmation = false
    @State private var lastThumbnailBufferToken: UInt?
    @State private var pendingScreenSharingAuth: PendingScreenSharingAuth?
    @State private var layoutSize = CGSize.zero
    @State private var appeared = false
    /// Where an open foldable's crease crosses the content, in content points (iPhone Duo inner panel).
    @State private var fold: ControlFold?
    /// The Mac shown on the stage page of a two-page layout. Rows pick it; nil means the first Mac.
    @State private var stagedHostID: UUID?
    @Environment(\.isPaper) private var isPaper
    @Environment(\.isNight) private var isNight
    /// The Mac last picked or used on the Paper or Night theme's desk. Home opens on it again.
    @AppStorage("control.macs.picked") private var deskMacKey = ""
    /// `ControlMacOrder` keys, one per line: the user's order, and found Macs they took off Home.
    @AppStorage("control.macs.order") private var macOrder = ""
    @AppStorage("control.macs.hidden") private var hiddenMacs = ""
    /// A found or paired Mac about to leave Home.
    @State private var pendingRemoval: (name: String, remove: () -> Void)?
    /// Measured height of Night Desk's top-left status header so notice banners never collide with it.
    @State private var nightHeaderHeight: CGFloat = 0
    /// Unfolded iPhone Duo (951 pt) and iPad regular-height layouts get two pages.
    /// Requiring regular vertical size class prevents Plus/Max iPhones in landscape (compact height) from cramping two columns.
    private var isWide: Bool {
        layoutSize.width >= ControlDesign.wideMinWidth && verticalSizeClass == .regular
    }
    /// Two pages side by side (book): the library on the left, the stage on the right.
    private var hasPages: Bool { fold.map(\.isVertical) ?? isWide }
    /// The Duo held like a laptop: the stage above the crease, the library below it.
    private var isLaptop: Bool { fold.map { !$0.isVertical } ?? false }

    private struct ActiveScreenSharingSession {
        let host: SavedScreenSharingHost
        let hostname: String
        let port: UInt16
        let credentials: RFBCredentials
    }

    private struct PendingScreenSharingAuth: Identifiable {
        var id: UUID { host.id }
        let host: SavedScreenSharingHost
        let hostname: String
        let port: UInt16
        let initialPassword: String
        var isEditingSaved: Bool = false
    }

    private enum SessionDestination: String, Identifiable {
        case sync, screenSharing, companion, apps
        var id: String { rawValue }
    }

    init(environment: ClientAppEnvironment, appLock: AppLockService, companion: BeetCodeRemoteSessionViewModel,
         screenSharing: ScreenSharingLibraryViewModel, usage: DailyStreamingUsage, unlock: StreamingUnlockStore,
         isTabVisible: Bool = true) {
        self.environment = environment
        self.appLock = appLock
        self.companion = companion
        self.screenSharing = screenSharing
        self.usage = usage
        self.unlock = unlock
        self.isTabVisible = isTabVisible
        hosts = environment.sharedHostsViewModel
        coordinator = environment.sessionCoordinator
        _renderer = StateObject(wrappedValue: VideoRendererViewModel(webRTCSessionManager: environment.webRTCSessionManager))
        _stats = StateObject(wrappedValue: SessionStatsViewModel(webRTCSessionManager: environment.webRTCSessionManager,
                                                               sessionCoordinator: environment.sessionCoordinator))
        _appStream = StateObject(wrappedValue: AppStreamViewModel(environment: environment))
    }

    private var syncHosts: [DiscoveredHostRow] {
        hosts.displayHosts.filter { !$0.isTerminalOnlyHost && ($0.isSaved || !isHidden("sync", $0.title)) }
    }
    private var savedScreenSharingHosts: [SavedScreenSharingHost] { screenSharing.savedHosts }
    private var nearbyScreenSharingHosts: [DiscoveredRFBHost] {
        screenSharing.unsavedNearbyHosts.filter { !isHidden("screen", $0.displayName) }
    }
    private func macKey(_ kind: String, _ name: String) -> String { "\(kind):\(name.lowercased())" }
    private func isHidden(_ kind: String, _ name: String) -> Bool {
        !hiddenMacs.isEmpty && hiddenMacs.components(separatedBy: "\n").contains(macKey(kind, name))
    }
    /// Off Home until it is chosen in Add a Mac. Its nearby Screen Sharing goes with it.
    private func hideMac(_ name: String) {
        unhideMac(name) // so a second removal never lists it twice
        hiddenMacs = (hiddenMacs.components(separatedBy: "\n") + [macKey("sync", name), macKey("screen", name)])
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private func unhideMac(_ name: String) {
        guard isHidden("sync", name) || isHidden("screen", name) else { return }
        let keys = [macKey("sync", name), macKey("screen", name)]
        hiddenMacs = hiddenMacs.components(separatedBy: "\n").filter { !keys.contains($0) }.joined(separator: "\n")
    }
    private var macCount: Int {
        syncHosts.count + savedScreenSharingHosts.count + nearbyScreenSharingHosts.count + companion.savedAssistants.count
    }
    private var isEmpty: Bool { macCount == 0 }
    private var availableCount: Int {
        syncHosts.filter(\.isAvailable).count
            + savedScreenSharingHosts.filter {
                screenSharing.isReachableLocally($0) || $0.isTailscale || $0.isLoopbackTunnel || $0.usesSSHTunnel
            }.count
            + nearbyScreenSharingHosts.count
            + companion.savedAssistants.filter { companion.availabilityByAddress[$0.address] == .reachable }.count
    }
    /// A desktop session kept running behind Home (the stream's Macs button minimizes it).
    private var isLive: Bool { coordinator.phase == .receiving && !coordinator.appStreamingOnlySession }
    /// A pending host confirmation always gets its card, whichever path started the
    /// connection: a prompt nobody can see would stall pairing until it times out.
    private var isShowingConnectionProgress: Bool {
        connectingHost != nil || companion.isPairing || coordinator.pendingHostConfirmation != nil
    }
    private var isBusy: Bool { isShowingConnectionProgress }
    private var hasPairedMac: Bool {
        syncHosts.contains(where: \.isSaved)
            || !savedScreenSharingHosts.isEmpty
            || !companion.savedAssistants.isEmpty
            || !HostsListViewModel.pinnedMacs().isEmpty
    }
    private var showsChecklist: Bool {
        !checklistDismissed && !isLive && !hasPairedMac
    }

    /// The Vamp mascot stands in for the wordmark while the moonlit Night desk is active.
    @ViewBuilder private var homeTitle: some View {
        if showsNightDesk || showsNightEmptyDesk {
            ControlSyncLogo(
                isAwake: isEmpty || deskSelection.map { $0.isLive || $0.status != .offline } ?? true,
                accessibilityName: "Vamp Control"
            )
        } else {
            ControlSerifWordmark()
        }
    }

    /// The wordmark in the nav bar. fixedSize stops it squeezing to "Va…"; hidden shared background drops its glass capsule.
    @ToolbarContentBuilder
    private var wordmarkToolbarItem: some ToolbarContent {
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarLeading) {
                homeTitle
                    .fixedSize()
            }
            .sharedBackgroundVisibility(.hidden)
            .controlHorizontalOnly()
        } else {
            ToolbarItem(placement: .topBarLeading) {
                homeTitle
                    .fixedSize()
            }
            .controlHorizontalOnly()
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if showsNightDesk {
                    nightDesk
                } else if showsNightEmptyDesk {
                    nightEmptyDesk
                } else {
                    ScrollView {
                        content
                            .opacity(isShowingConnectionProgress && !hasPages ? 0.45 : 1)
                            .padding(.horizontal, ControlDesign.gutter)
                            .padding(.top, ControlDesign.gap)
                            .padding(.bottom, ControlDesign.section)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .background {
                ControlHingeReader(fold: $fold)
                ControlWindowScreenReader { screen in
                    environment.activeWindowScreen = screen
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { layoutSize = $0 }
            .controlAnimation(.smooth, value: fold)
            .controlAnimation(.smooth, value: isWide)
            .controlAnimation(.smooth, value: notice)
            .controlAnimation(.smooth, value: isLive)
            .controlAnimation(.smooth, value: isShowingConnectionProgress)
            .task(id: isLive) {
                // Keeps each Mac's card close to its screen as the session ends. Desktop sessions
                // only: an app-window session is not a picture of the Mac. Skip while backgrounded
                // (e.g. during PiP) or when the frame hasn't changed.
                while isLive, !Task.isCancelled {
                    if scenePhase == .active, let frame = renderer.latestPixelBuffer, let hostID = coordinator.lastEndpoint?.id {
                        let token = UInt(bitPattern: Unmanaged.passUnretained(frame).toOpaque())
                        if token != lastThumbnailBufferToken {
                            lastThumbnailBufferToken = token
                            thumbnails.record(frame, for: hostID)
                        }
                    }
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            .task(id: isLive) {
                // The Mac's own app names and icons, for Home to offer next time.
                guard isLive, coordinator.negotiatedCapabilities?.supportsAppStreaming == true,
                      let hostID = coordinator.lastEndpoint?.id else { return }
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, destination != .apps else { return }
                rememberApps(await appStream.runningApplications(atLeast: 6), for: hostID)
            }
            .onReceive(appStream.$applications) { list in
                if let hostID = coordinator.lastEndpoint?.id { rememberApps(list, for: hostID) }
            }
            #if SCREENSHOTS
            .onReceive(hosts.$hosts) { thumbnails.seedSamples(for: $0.map(\.id)) }
            .onReceive(screenSharing.$savedHosts) { thumbnails.seedSamples(for: $0.map(\.id)) }
            .onAppear {
                thumbnails.seedSamples(for: hosts.hosts.map(\.id) + screenSharing.savedHosts.map(\.id))
            }
            .task {
                // Screenshot builds only: `-VampSampleSession YES` opens the session view on the first
                // fictional desktop, with no Mac connected; `apps` opens it as an app window, `locked` and
                // `unlock` as a locked Mac without and with Remote Unlock.
                let sample = UserDefaults.standard.string(forKey: "VampSampleSession") ?? ""
                guard ["YES", "apps", "locked", "unlock"].contains(sample),
                      let path = (UserDefaults.standard.string(forKey: "VampSampleThumbnails") ?? "").split(separator: ",").first,
                      let image = UIImage(contentsOfFile: String(path)) else { return }
                try? await Task.sleep(for: .seconds(1.5))
                destination = sample == "apps" ? .apps : .sync
                // After the session view has started its renderer, which clears any frame.
                try? await Task.sleep(for: .seconds(1))
                if sample == "apps" { appStream.showSample(name: "Safari", size: image.size) }
                renderer.showSample(image)
                if ["locked", "unlock"].contains(sample) { coordinator.showSampleLock(offersUnlock: sample == "unlock") }
            }
            #endif
            .background { ControlBackground() }
            .refreshable { await refresh() }
            .navigationBarTitleDisplayMode(.inline)
            #if SCREENSHOTS
            .modifier(DisableDuoVerticalBarModifier())
            #endif
            .toolbar {
                wordmarkToolbarItem

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if showsNightDesk && isLive {
                        Button(action: closeSession) {
                            Text("End")
                                .fontWeight(.semibold)
                                .foregroundStyle(ControlDesign.endInk)
                        }
                        .accessibilityLabel(Text("End session on \(liveHost?.title ?? coordinator.connectedHostName ?? String(localized: "your Mac"))"))
                    } else {
                        Button {
                            AppHaptics.selection()
                            guideTopic = !hasPairedMac ? .setup : .controls
                        } label: {
                            Label("Guide & help", systemImage: "questionmark")
                        }
                        .accessibilityIdentifier("control.guideTop")
                    }

                    Button {
                        addMac()
                    } label: {
                        Label("Add a Mac", systemImage: "plus")
                    }
                    .accessibilityIdentifier("control.addMacTop")
                    .disabled(isBusy)
                }
            }
            .onAppear { appeared = true }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isShowingConnectionProgress {
                    let progressCard = ControlConnectionProgress(
                        name: connectingHost?.title ?? coordinator.pendingHostConfirmation?.hostName,
                        fingerprint: connectingHost == nil ? nil : environment.clientIdentity.publicKeyFingerprint,
                        isApproved: coordinator.phase == .waitingForMedia,
                        isKnown: connectingHost?.isSaved == true,
                        awaitsAnswer: coordinator.phase == .negotiating,
                        hostConfirmation: coordinator.pendingHostConfirmation,
                        usesOlderSync: connectingHost != nil && coordinator.hostUsesLegacyHandshake,
                        onConfirmHost: coordinator.confirmPendingHost,
                        onCancel: cancelConnection
                    )
                    Group {
                        if verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize {
                            ScrollView {
                                progressCard
                            }
                            .frame(maxHeight: max(layoutSize.height * 0.58, 220))
                        } else {
                            progressCard
                        }
                    }
                    .frame(width: stagePageWidth)
                    .frame(maxWidth: .infinity, alignment: hasPages ? .trailing : .center)
                    .padding(.horizontal, ControlDesign.gutter)
                    .padding(.top, ControlDesign.stack)
                    .padding(.bottom, ControlDesign.gap)
                    .background {
                        if !hasPages { ControlEdgeFade(edge: .bottom) }
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showsDesk, !hasPages, let mac = deskSelection {
                    ControlDeskBar(mac: mac, onEnd: closeSession)
                        .frame(maxWidth: ControlDesign.readableWidth)
                        .padding(.horizontal, 14)
                        .padding(.vertical, ControlDesign.gap)
                        .frame(maxWidth: .infinity)
                        .background { ControlEdgeFade(edge: .bottom) }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if addsMacOnPage, let fold, fold.isVertical, layoutSize.width > 0 {
                ControlAddMacView(hosts: hosts, companion: companion, screenSharing: screenSharing, onConnectSync: { host in
                    addsMacOnPage = false
                    connect(host)
                }, onConnectScreenSharing: { host, password in
                    addsMacOnPage = false
                    connectScreenSharing(host, passwordOverride: password)
                }, initialSource: preferredAddMacSource, onClose: {
                    addsMacOnPage = false
                    preferredAddMacSource = nil
                    presentPairedCompanion()
                })
                // The right page, from the hardware secondary edge to the trailing edge.
                .frame(width: max(layoutSize.width - fold.secondaryStart, 320), height: max(layoutSize.height, 320))
                .clipped()
                .overlay(alignment: .leading) {
                    Rectangle().fill(ControlDesign.line).frame(width: 0.6)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .controlAnimation(.smooth, value: addsMacOnPage)
        .onChange(of: fold) { _, fold in
            // Folding closed or into a laptop mid-flow carries on as the usual sheet.
            if addsMacOnPage, fold?.isVertical != true {
                addsMacOnPage = false
                showsAddMac = true
            }
        }
        .sheet(isPresented: $showsAddMac, onDismiss: {
            preferredAddMacSource = nil
            presentPairedCompanion()
        }) {
            ControlAddMacView(hosts: hosts, companion: companion, screenSharing: screenSharing, onConnectSync: { host in
                showsAddMac = false
                connect(host)
            }, onConnectScreenSharing: { host, password in
                showsAddMac = false
                connectScreenSharing(host, passwordOverride: password)
            }, initialSource: preferredAddMacSource)
            .controlPresentationSizing(.form)
        }
        .sheet(item: $pendingScreenSharingAuth) { pending in
            ScreenSharingCredentialsSheet(
                host: pending.host,
                initialPassword: pending.initialPassword,
                allowsEditingEndpoint: true,
                onSaveOnly: pending.isEditingSaved ? { updatedHost, password in
                    _ = screenSharing.saveHost(updatedHost, password: password)
                    pendingScreenSharingAuth = nil
                } : nil
            ) { updatedHost, password in
                let saved = screenSharing.saveHost(updatedHost, password: password)
                pendingScreenSharingAuth = nil
                connectScreenSharing(saved, passwordOverride: password)
            }
            .controlPresentationSizing(.form)
        }
        .sheet(isPresented: $showsPaywall) {
            StreamingPaywallView(unlockStore: unlock, usage: usage, onDismiss: { showsPaywall = false })
        }
        .sheet(item: $guideTopic) { topic in
            ControlGuideView(
                initialTopic: topic,
                onAddMac: {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        addMac()
                    }
                },
                onReplayWalkthrough: {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        showsOnboarding = true
                    }
                }
            )
            .controlPresentationSizing(.page)
        }
        .sheet(isPresented: $showsOnboarding, onDismiss: {
            onboardingCompleted = true
        }) {
            ControlOnboardingView { startAddMac in
                onboardingCompleted = true
                showsOnboarding = false
                if startAddMac {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(280))
                        addMac()
                    }
                }
            }
            .controlPresentationSizing(.page)
        }
        .fullScreenCover(item: $destination) { destination in
            switch destination {
            case .sync:
                MirrorFullscreenStreamView(environment: environment, rendererVM: renderer, statsVM: stats,
                                           pictureInPicture: pictureInPicture,
                                           onClose: closeSession, onOpenApps: openApps,
                                           restoresDesktop: restoresDesktop,
                                           restoreDisplayID: restoresDesktop ? savedDesktopDisplayID : nil,
                                           onMinimize: minimizeSession,
                                           switchableMacs: switchableMacs, onSwitchMac: switchToMac)
                    .ignoresSafeArea(.container)
                    .preferredColorScheme(isPaper ? .light : .dark)
                    // Session chrome keeps the monospaced voice it was laid out and tested with.
                    .fontDesign(.monospaced)
            case .screenSharing:
                if let active = activeScreenSharing {
                    ScreenSharingSessionView(
                        host: active.host,
                        connectHostname: active.hostname,
                        connectPort: active.port,
                        credentials: active.credentials,
                        appLock: appLock,
                        switchableMacs: switchableMacs,
                        onSwitchMac: switchToMac,
                        onUpdateCredentials: { updatedHost, newPassword in
                            _ = screenSharing.saveHost(updatedHost, password: newPassword)
                        },
                        onConnected: { hostID in
                            screenSharing.markConnected(hostID)
                        },
                        onConnectionStateChanged: { connected in
                            if connected {
                                usage.startSession()
                            } else if coordinator.phase != .receiving {
                                usage.stopSession()
                            }
                        },
                        onThumbnail: { image in
                            thumbnails.record(image, for: active.host.id)
                        },
                        onClose: closeSession
                    )
                    .ignoresSafeArea(.container)
                    .preferredColorScheme(isPaper ? .light : .dark)
                } else {
                    VStack(spacing: 16) {
                        Text("Screen Sharing ended")
                            .font(.headline)
                            .foregroundStyle(ControlDesign.chrome)
                        Button("Back to Macs", action: closeSession)
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ControlDesign.canvas.ignoresSafeArea())
                    .preferredColorScheme(isPaper ? .light : .dark)
                }
            case .apps:
                AppStreamBrowserView(
                    environment: environment,
                    vm: appStream,
                    chrome: .control,
                    pictureInPicture: pictureInPicture,
                    appLockEnabled: appLock.isEnabled,
                    lockedScreen: { isViewOnly in
                        AnyView(HostLockedUnlockView(sessionCoordinator: coordinator, isViewOnly: isViewOnly,
                                                     topSafeInset: 0, bottomSafeInset: 0, onLeave: leaveApps))
                    },
                    onClose: leaveApps
                )
                    .fontDesign(.monospaced)
            case .companion:
                if let session = companion.session {
                    BeetCodeRemoteView(session: session, clientName: "Vamp Control", hostProductName: "Vamp Companion",
                                       presentationBackground: ControlDesign.canvas, onClose: closeSession,
                                       onRefresh: { await companion.refreshStatus() })
                        // Drawn for dark only.
                        .preferredColorScheme(.dark)
                        .environment(\.isPaper, false)
                        .fontDesign(.monospaced)
                } else {
                    VStack(spacing: 16) {
                        Text("Connection ended")
                            .font(.headline)
                            .foregroundStyle(ControlDesign.chrome)
                        Button("Back to Macs", action: closeSession)
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ControlDesign.canvas.ignoresSafeArea())
                    .preferredColorScheme(isPaper ? .light : .dark)
                }
            }
        }
        .confirmationDialog(Text("Remove \(pendingRemoval?.name ?? "")?"), isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), titleVisibility: .visible) {
            // Held here: closing the dialog clears `pendingRemoval` before the button's action runs.
            if let removal = pendingRemoval {
                Button("Remove from Macs", role: .destructive) {
                    withAnimation(.smooth(duration: 0.3)) { removal.remove() }
                }
            }
        } message: {
            Text("You can bring it back with Add a Mac.")
        }
        .confirmationDialog("Forget this Mac?", isPresented: Binding(
            get: { pendingForget != nil || pendingForgetScreenSharing != nil },
            set: { if !$0 { pendingForget = nil; pendingForgetScreenSharing = nil } }
        ), titleVisibility: .visible) {
            let forgotten = pendingForget, forgottenScreenSharing = pendingForgetScreenSharing
            Button("Forget Mac", role: .destructive) {
                if let forgotten { companion.forget(forgotten) }
                if let forgottenScreenSharing {
                    thumbnails.prune(keeping: Set(hosts.hosts.map(\.id) + screenSharing.savedHosts.filter { $0.id != forgottenScreenSharing.id }.map(\.id)))
                    screenSharing.forgetHost(forgottenScreenSharing.id)
                }
            }
        } message: {
            Text(pendingForgetScreenSharing != nil
                 ? "This removes the saved Mac and any password stored in Keychain."
                 : "You’ll need its pairing code to connect again.")
        }
        .task {
            renderer.onNeedsKeyframe = { [weak coordinator = coordinator] in
                coordinator?.requestKeyframeRefresh(reason: "decode error")
            }
            configurePictureInPicture()
            renderer.startReceiving()
            stats.start(refreshInterval: 1)
            #if SCREENSHOTS
            if !UserDefaults.standard.bool(forKey: "VampScreenshotDisableLiveDiscovery") {
                await hosts.start()
                await companion.refreshAvailability()
            }
            #else
            await hosts.start()
            await companion.refreshAvailability()
            #endif
            deepLinkRouter.markStoreReady()
            handlePendingDeepLinkIfUnlocked()
            #if !SCREENSHOTS
            if !onboardingCompleted {
                let storedPeers = (try? await environment.trustedPeerStore.trustedPeers()) ?? []
                if !storedPeers.isEmpty || hasPairedMac {
                    onboardingCompleted = true
                } else {
                    try? await Task.sleep(for: .milliseconds(900))
                    if !Task.isCancelled && !appLock.isLocked && !onboardingCompleted && !showsAddMac && destination == nil {
                        showsOnboarding = true
                    }
                }
            }
            #endif
        }
        .onDisappear {
            if destination == nil && !isLive && connectingHost == nil && !pictureInPicture.isActive && !pictureInPicture.isStarting {
                stats.stop()
                renderer.stopReceiving()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            screenSharing.refresh()
            Task { await hosts.handleSceneBecameActive(); await companion.refreshAvailability() }
        }
        .onChange(of: usage.secondsUsedToday) { _, _ in
            // The cap ends a live session, open or minimized, and presents Pro in its place.
            guard StreamingUnlockStore.isEnforced, !unlock.isEffectivelyUnlocked, !usage.hasTimeRemaining,
                  destination != nil || isLive else { return }
            closeSession()
            showsPaywall = true
        }
        .onChange(of: coordinator.activeSessionID) { _, id in
            if id != nil { renderer.startReceiving() }
        }
        .onChange(of: coordinator.hostLockState) { _, newState in
            if newState == .lockedOrLoginWindow,
               coordinator.phase == .waitingForMedia,
               destination == nil,
               !coordinator.appStreamingOnlySession {
                connectingHost = nil
                notice = nil
                usage.startSession()
                restoresDesktop = false
                destination = .sync
                AppHaptics.selection()
            }
        }
        .onChange(of: coordinator.phase) { _, phase in
            switch phase {
            case .receiving:
                connectingHost = nil
                notice = nil
                if let pendingAction = pendingPostConnectShortcut {
                    pendingPostConnectShortcut = nil
                    postConnectTask?.cancel()
                    let hostName = coordinator.connectedHostName ?? "your Mac"
                    if coordinator.sendShortcut(pendingAction) {
                        AppHaptics.selection()
                        if pendingAction == .sleepMac {
                            notice = String(localized: "Put \(hostName) to sleep.")
                            postConnectTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(500))
                                guard !Task.isCancelled else { return }
                                closeSession()
                            }
                            return
                        } else if pendingAction == .lockScreen {
                            notice = String(localized: "Locked \(hostName).")
                            postConnectTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(500))
                                guard !Task.isCancelled else { return }
                                closeSession()
                            }
                            return
                        }
                    } else {
                        notice = String(localized: "\(hostName) is in View Only mode and can’t run remote power commands.")
                    }
                }
                usage.startSession()
                let opensApps = startsWithApps && coordinator.negotiatedCapabilities?.supportsAppStreaming == true
                startsWithApps = false
                if !opensApps && !coordinator.appStreamingOnlySession {
                    appStream.launchWhenListed = nil
                }
                if coordinator.appStreamingOnlySession {
                    destination = .apps
                } else if opensApps {
                    openApps()
                } else {
                    restoresDesktop = false
                    destination = .sync
                }
                AppHaptics.selection()
            case .error where coordinator.isRecoveringTransport && destination == .sync && !pictureInPicture.isActive:
                // A brief drop: the session stays open and says so itself. If the socket does
                // not come back, the full reconnect moves to .idle and leaves through Home.
                notice = coordinator.errorMessage
                usage.stopSession()
            case .error:
                connectingHost = nil
                pendingPostConnectShortcut = nil
                startsWithApps = false
                appStream.launchWhenListed = nil
                let message = coordinator.blockedState?.message ?? coordinator.errorMessage
                    ?? String(localized: "Couldn’t reach your Mac. Check that Vamp Sync is open and try again.")
                notice = message.replacingOccurrences(of: "Vamp Host", with: "Vamp Sync")
                pipQualityTask?.cancel()
                pipQualityTask = nil
                pictureInPicture.stop()
                usage.stopSession()
                destination = nil
            case .waitingForMedia where coordinator.appStreamingOnlySession:
                // An app-only host starts no capture until a window is named, so the app browser is the session.
                connectingHost = nil
                notice = nil
                usage.startSession()
                destination = .apps
                AppHaptics.selection()
            case .waitingForMedia where coordinator.hostLockState == .lockedOrLoginWindow && !coordinator.appStreamingOnlySession:
                // Connecting directly to a locked Mac: open the session view right away so the
                // Remote Unlock overlay appears even before capture delivers a first frame.
                connectingHost = nil
                notice = nil
                usage.startSession()
                restoresDesktop = false
                destination = .sync
                AppHaptics.selection()
            case .idle:
                connectingHost = nil
                pendingPostConnectShortcut = nil
                startsWithApps = false
                appStream.launchWhenListed = nil
                postConnectTask?.cancel()
                postConnectTask = nil
                pipQualityTask?.cancel()
                pipQualityTask = nil
                pictureInPicture.stop()
                // Backgrounding disconnects to idle. Without stopping the meter here the
                // free allowance kept counting the whole time the app was away, and the
                // session was cut for "time used" moments after returning.
                usage.stopSession()
                if destination == .sync { destination = nil }
            default: break
            }
            syncPictureInPictureEligibility()
        }
        .onChange(of: companion.session?.address) { _, address in
            // Companion sessions stream the Mac too, so they use the same daily allowance.
            guard address != nil else {
                if coordinator.phase != .receiving { usage.stopSession() }
                if destination == .companion { destination = nil }
                return
            }
            guard allowsNewSession else {
                companion.disconnect()
                if showsAddMac { showsAddMac = false }
                addsMacOnPage = false
                showsPaywall = true
                return
            }
            usage.startSession()
            Task { await coordinator.endSession() }
            if showsAddMac { showsAddMac = false }
            else { addsMacOnPage = false; destination = .companion }
        }
        .onChange(of: companion.lastError) { _, error in
            if !showsAddMac && !addsMacOnPage { notice = error.map(ControlDesign.companionMessage) }
        }
        .onChange(of: deepLinkRouter.pendingRequest) { _, _ in
            handlePendingDeepLinkIfUnlocked()
        }
        .onChange(of: appLock.isLocked) { _, locked in
            if locked {
                pictureInPicture.stop()
            } else {
                handlePendingDeepLinkIfUnlocked()
            }
            syncPictureInPictureEligibility()
        }
        .onChange(of: appLock.isEnabled) { _, _ in
            syncPictureInPictureEligibility()
        }
        .onChange(of: autoStartPiP) { _, _ in
            syncPictureInPictureEligibility()
        }
        .onChange(of: coordinator.hostLockState) { _, _ in
            syncPictureInPictureEligibility()
        }
        .onChange(of: renderer.hasDecodedFrame) { _, _ in
            syncPictureInPictureEligibility()
        }
        .onChange(of: destination) { _, _ in
            syncPictureInPictureEligibility()
        }
        .onChange(of: hosts.hosts) { _, _ in
            appShelf.prune(keeping: Set(hosts.hosts.map(\.id)))
            thumbnails.prune(keeping: Set(hosts.hosts.map(\.id) + screenSharing.savedHosts.map(\.id)))
            ControlDeepLinkRouter.updateQuickActions(syncHosts: syncHosts, screenSharingHosts: savedScreenSharingHosts)
        }
        .onChange(of: screenSharing.savedHosts) { _, _ in
            thumbnails.prune(keeping: Set(hosts.hosts.map(\.id) + screenSharing.savedHosts.map(\.id)))
            ControlDeepLinkRouter.updateQuickActions(syncHosts: syncHosts, screenSharingHosts: savedScreenSharingHosts)
        }
        .onReceive(NotificationCenter.default.publisher(for: .controlRequestAddMac)) { _ in
            addMac()
        }
        .onReceive(NotificationCenter.default.publisher(for: .controlRequestRefresh)) { _ in
            Task { await refresh() }
        }
        .confirmationDialog(
            "Confirm action from link",
            isPresented: $showsDeepLinkConfirmation,
            titleVisibility: .visible
        ) {
            Button("Continue") {
                if let confirmed = pendingDeepLinkConfirmation {
                    pendingDeepLinkConfirmation = nil
                    executeDeepLink(confirmed)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeepLinkConfirmation = nil
            }
        } message: {
            Text(deepLinkConfirmationMessage)
        }
        .onAppear {
            ControlDeepLinkRouter.updateQuickActions(syncHosts: syncHosts, screenSharingHosts: savedScreenSharingHosts)
            handlePendingDeepLinkIfUnlocked()
        }
    }

    // MARK: Layout

    @ViewBuilder private var content: some View {
        if isLaptop, let fold {
            // Duo held like a laptop: the Mac's screen stands above the hardware fold band, the library lies below.
            let upperSpan = max(fold.primaryEnd - ControlDesign.gap, 160)
            VStack(alignment: .leading, spacing: fold.bandThickness) {
                hero(fitting: upperSpan)
                    .frame(height: upperSpan, alignment: .bottom)
                library
            }
            .frame(maxWidth: ControlDesign.maxWidth, alignment: .leading)
        } else if hasPages {
            // Unfolded Duo held like a book: the pages split cleanly around the hardware fold band
            // so neither column straddles the crease. The library is the left page; the chosen Mac's stage the right.
            let pageSpacing = fold.map(\.bandThickness) ?? ControlDesign.section
            HStack(alignment: .top, spacing: pageSpacing) {
                library.frame(width: libraryPageWidth, alignment: .leading)
                stage.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: ControlDesign.wideMaxWidth, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: ControlDesign.section) {
                status
                notices
                if showsDesk { desk } else { hero }
                setupChecklist
                if !showsDesk { otherMacs }
                promo
                footnote
            }
            .frame(maxWidth: ControlDesign.readableWidth, alignment: .leading)
        }
    }

    /// The left page: what is here, every Mac, and the way to add one.
    private var library: some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            status
            notices
            if hasPages { if showsDesk { desk } else { allMacs } } else { otherMacs }
            setupChecklist
            promo
            if fold != nil, !isEmpty, !deckLearned {
                ControlFoldTip().controlAppear(appeared, delay: 0.18)
            }
            footnote
        }
    }

    private var libraryPageWidth: CGFloat {
        // Subtract leading horizontal gutter so the left column stops cleanly at `fold.primaryEnd`.
        fold.map { max($0.primaryEnd - ControlDesign.gutter, 240) } ?? 340
    }

    /// The right page's width in the scroll view, for overlays that must stay on it.
    private var stagePageWidth: CGFloat? {
        guard hasPages, layoutSize.width > 0 else { return nil }
        let spacing = fold.map(\.bandThickness) ?? ControlDesign.section
        let content = min(layoutSize.width - ControlDesign.gutter * 2, ControlDesign.wideMaxWidth)
        return max(content - libraryPageWidth - spacing, 280)
    }

    /// The right page: the chosen Mac as its screen, what the next session will use, and,
    /// on a foldable, what folding it does.
    private var stage: some View {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            hero
            if !isEmpty && !isLive {
                if let saved = heroScreenSharing {
                    ControlConfigSection(command: "config rfb", label: "Screen Sharing options",
                                         note: "Built-in macOS Screen Sharing uses your Mac’s own sharing service. Adjust responsiveness, fit, and View Only anytime from the in-session ⋯ menu.") {
                        Button {
                            let target = screenSharing.resolvedConnectTarget(for: saved)
                            pendingScreenSharingAuth = PendingScreenSharingAuth(
                                host: saved,
                                hostname: target.hostname,
                                port: target.port,
                                initialPassword: screenSharing.savedPassword(for: saved.id) ?? "",
                                isEditingSaved: true
                            )
                        } label: {
                            ControlValueRow(key: "Edit Connection & Credentials", value: "→")
                        }
                        .buttonStyle(ControlRowPressStyle())
                        ControlRule()
                        Button {
                            guideTopic = .setup
                        } label: {
                            ControlValueRow(key: "Screen Sharing Guide & Tips", value: "→")
                        }
                        .buttonStyle(ControlRowPressStyle())
                    }
                    .controlAppear(appeared, delay: 0.14)
                } else if heroNearbyScreenSharing != nil {
                    ControlConfigSection(command: "screensharing", label: "Ready without a Mac app",
                                         note: "Tap Connect above to sign in with your Mac short username (run `whoami` in Terminal if unsure) and login password.") {
                        Button {
                            guideTopic = .setup
                        } label: {
                            ControlValueRow(key: "Screen Sharing Guide & Tips", value: "→")
                        }
                        .buttonStyle(ControlRowPressStyle())
                    }
                    .controlAppear(appeared, delay: 0.14)
                } else {
                    ControlSessionSetup(environment: environment)
                        .controlAppear(appeared, delay: 0.14)
                }
            }
        }
    }

    /// Step-by-step setup checklist for first-time setup; disappears once a Mac is paired or dismissed.
    @ViewBuilder private var setupChecklist: some View {
        if showsChecklist {
            ControlSetupChecklist(
                hasDiscoveredMac: !syncHosts.isEmpty || !nearbyScreenSharingHosts.isEmpty,
                hasPairedMac: hasPairedMac,
                isRefreshing: isRefreshing,
                onAddMac: { preferred in addMac(preferred) },
                onRefresh: { Task { await refresh() } },
                onOpenGuide: { guideTopic = $0 },
                onDismiss: {
                    withAnimation(reduceMotion ? nil : .snappy) { checklistDismissed = true }
                }
            )
            .controlAppear(appeared, delay: 0.14)
        }
    }

    /// The shared Vamp Sync promo card: idle only, never while a session is live or while the checklist is visible.
    @ViewBuilder private var promo: some View {
        if !isLive && !showsChecklist {
            ControlPromoCard().controlAppear(appeared, delay: 0.16)
        }
    }

    /// The home's last comment line, on the shared text column.
    private var footnote: some View {
        ControlPrivacyFootnote().padding(.leading, ControlDesign.inset)
    }

    // MARK: $ vamp status

    /// One meta line: how many Macs are ready, and over which kind of network.
    private var status: some View {
        HStack(spacing: ControlDesign.gap) {
            ControlPulseDot(color: availableCount > 0 ? ControlDesign.available : ControlDesign.secondary.opacity(0.55),
                            isLive: false)
            Group {
                if isEmpty {
                    Text("No Macs yet")
                } else {
                    // The desk draws a Mac once, however many ways there are to reach it.
                    let drawn = showsDesk ? deskMacs : nil
                    Text("\(Text("\(drawn?.filter { $0.status == .online }.count ?? availableCount) of \(drawn?.count ?? macCount) ready")) · \(Text(networkLabel))")
                }
            }
            .font(.system(.caption2, design: .monospaced).weight(.semibold))
            .textCase(.uppercase).tracking(1.1)
            .foregroundStyle(ControlDesign.secondary)
            .lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(.leading, showsDesk ? 0 : ControlDesign.inset)
        .accessibilityElement(children: .combine)
        .controlAppear(appeared)
    }

    private var networkLabel: LocalizedStringKey {
        if let host = syncHosts.first(where: \.isAvailable) ?? syncHosts.first {
            return isTailscale(host) ? "tailscale · no relay" : "local · no relay"
        }
        if let saved = savedScreenSharingHosts.first {
            if saved.usesSSHTunnel { return "ssh tunnel · no relay" }
            return saved.isTailscale ? "tailscale · no relay" : (saved.isLoopbackTunnel ? "tunnel · no relay" : "local · no relay")
        }
        if !nearbyScreenSharingHosts.isEmpty {
            return "local · no relay"
        }
        if let saved = companion.savedAssistants.first {
            return saved.connectionKind == .tailscale ? "tailscale · no relay" : "private · no relay"
        }
        return "—"
    }

    @ViewBuilder private var notices: some View {
        if let notice {
            ControlNotice(message: notice) { self.notice = nil }
        }
        if case .localNetworkIssue(let message) = hosts.state {
            ControlNotice(message: message, onDismiss: nil)
        }
    }

    // MARK: The desk (Paper theme)

    /// Accessibility text sizes keep the lists, which give names the whole width.
    private var showsDesk: Bool { isPaper && !dynamicTypeSize.isAccessibilitySize && !isLaptop && !(isEmpty && !isLive) }

    private var deskMacs: [ControlDesk.Mac] {
        // A Mac reachable both ways stands on the desk once; its menu has the other way in.
        // Also while Vamp Sync is still being checked, or the second one would come and go.
        let isDrawn = { (nearby: DiscoveredRFBHost) in
            syncHosts.contains { $0.title == nearby.displayName && syncStatus($0) != .offline }
        }
        var macs = syncHosts.map { host in
            ControlDesk.Mac(id: host.id.uuidString, name: host.title, source: "sync",
                            route: isTailscale(host) ? "tailscale" : "local", status: syncStatus(host),
                            thumbnail: thumbnails.images[host.id], isLive: host.id == liveHost?.id, stageID: host.id,
                            open: { host.id == liveHost?.id ? openSession() : connect(host) },
                            apps: appShelf.apps[host.id] ?? ControlAppShelf.builtIn,
                            openApp: { openApp($0, on: host) }, menu: AnyView(Group {
                                if let nearby = nearbyScreenSharingHosts.first(where: { $0.displayName == host.title }), isDrawn(nearby) {
                                    Button("Connect with Screen Sharing", systemImage: "display") { connectNearbyScreenSharing(nearby) }
                                }
                                syncMenu(host)
                            }), key: macKey("sync", host.title),
                            remove: host.id == liveHost?.id ? nil : { askToRemove(host) })
        }
        // Added by address, a live Mac may not be in the list.
        if isLive, liveHost == nil {
            macs.insert(ControlDesk.Mac(id: "live", name: heroName, source: "sync", route: "private", status: .online,
                                        isLive: true, open: openSession, key: macKey("sync", heroName)), at: 0)
        }
        macs += savedScreenSharingHosts.map { saved in
            ControlDesk.Mac(id: saved.id.uuidString, name: saved.displayName, source: "screen sharing",
                            route: screenSharingRoute(saved), status: screenSharingStatus(saved),
                            thumbnail: thumbnails.images[saved.id], stageID: saved.id,
                            open: { connectScreenSharing(saved) }, menu: AnyView(screenSharingMenu(saved)),
                            key: macKey("screen", saved.displayName), remove: { pendingForgetScreenSharing = saved })
        }
        macs += nearbyScreenSharingHosts.filter { !isDrawn($0) }.map { nearby in
            ControlDesk.Mac(id: nearby.id, name: nearby.displayName, source: "screen sharing", route: "nearby",
                            status: .online, open: { connectNearbyScreenSharing(nearby) },
                            key: macKey("screen", nearby.displayName),
                            remove: { pendingRemoval = (nearby.displayName, { hideMac(nearby.displayName) }) })
        }
        macs += companion.savedAssistants.map { saved in
            ControlDesk.Mac(id: saved.id, name: companionName(saved), source: "companion",
                            route: saved.connectionKind == .tailscale ? "tailscale" : "private",
                            status: companionStatus(saved), open: { connectCompanion(saved) },
                            menu: AnyView(Button("Forget Mac", systemImage: "trash", role: .destructive) { pendingForget = saved }),
                            key: macKey("companion", companionName(saved)), remove: { pendingForget = saved })
        }
        // Every tile needs a key of its own.
        var uses: [String: Int] = [:]
        for index in macs.indices {
            let count = uses[macs[index].key, default: 0]
            uses[macs[index].key] = count + 1
            if count > 0 { macs[index].key += "#\(count + 1)" }
        }
        return ControlMacOrder.sorted(macs, by: macOrder.components(separatedBy: "\n"), key: \.key)
    }

    private func askToRemove(_ host: DiscoveredHostRow) {
        pendingRemoval = (host.title, {
            hosts.removeSavedHost(host.id)
            hideMac(host.title)
        })
    }

    /// A Mac keeps its place from the first time it is seen, so a new one always joins at the end.
    private func rememberOrder(of keys: [String]) {
        let known = macOrder.components(separatedBy: "\n").filter { !$0.isEmpty }
        let new = keys.filter { !known.contains($0) }
        if !new.isEmpty { macOrder = (known + new).joined(separator: "\n") }
    }

    private var deskSelection: ControlDesk.Mac? {
        let macs = deskMacs
        // Two pages: the right page shows the picked Mac, so mark the one it shows.
        if hasPages { return macs.first { $0.isLive || ($0.stageID != nil && $0.stageID == (heroSync?.id ?? heroScreenSharing?.id)) } }
        return macs.first { $0.key == deskMacKey } ?? macs.first(where: \.isLive) ?? macs.first
    }

    private var desk: some View {
        ControlDesk(macs: deskMacs, selectedID: deskSelection?.id, renderer: renderer, onSelect: { mac in
            deskMacKey = mac.key
            guard hasPages else { return }
            if let stageID = mac.stageID { stagedHostID = stageID } else { mac.open() }
        }, showsLivePicture: !hasPages)
        // The desk line runs from edge to edge.
        .padding(.horizontal, hasPages ? 0 : -ControlDesign.gutter)
        .disabled(isBusy)
        .onChange(of: isLive) { _, live in if live { deskMacKey = deskMacs.first(where: \.isLive)?.key ?? "" } }
        .controlAppear(appeared, delay: 0.08)
    }

    // MARK: The desk (Night theme)

    /// Portrait phone (and standard split widths >= 350 pt) below xxLarge Dynamic Type use the
    /// moonlit desk. Wide iPad, Slide Over (< 350 pt), landscape, folded, and larger Dynamic Type
    /// sizes keep the full-width lists on the same moonlit wall.
    private var supportsNightDeskLayout: Bool {
        isNight
            && dynamicTypeSize < .xxLarge
            && !hasPages
            && !isLaptop
            && verticalSizeClass != .compact
            && (layoutSize.width == 0 || layoutSize.width >= 350)
    }

    private var showsNightDesk: Bool {
        supportsNightDeskLayout && !(isEmpty && !isLive)
    }

    private var showsNightEmptyDesk: Bool {
        supportsNightDeskLayout && isEmpty && !isLive
    }

    private var isNightRoomVisible: Bool {
        isTabVisible && destination == nil && !showsAddMac && !showsOnboarding && guideTopic == nil
    }

    private var nightEmptyDesk: some View {
        ControlNightEmptyDesk(
            isVisible: isNightRoomVisible,
            isSearching: isRefreshing,
            onAdd: { addMac($0) },
            onRefresh: { Task { await refresh() } },
            onOpenGuide: { guideTopic = $0 }
        )
        .disabled(isBusy)
        .overlay(alignment: .top) {
            VStack(spacing: ControlDesign.gap) { notices }
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, 38)
        }
    }

    private var nightDesk: some View {
        let macs = deskMacs
        let liveName = liveHost?.title ?? coordinator.connectedHostName
        return Group {
            if let mac = deskSelection {
                let editScreenSharingAction: (() -> Void)? = {
                    guard let saved = savedScreenSharingHosts.first(where: { $0.id.uuidString == mac.id }) else { return nil }
                    return {
                        let target = screenSharing.resolvedConnectTarget(for: saved)
                        pendingScreenSharingAuth = PendingScreenSharingAuth(
                            host: saved,
                            hostname: target.hostname,
                            port: target.port,
                            initialPassword: screenSharing.savedPassword(for: saved.id) ?? "",
                            isEditingSaved: true
                        )
                    }
                }()
                let otherLiveName: String? = (isLive && !mac.isLive) ? (liveName ?? String(localized: "your Mac")) : nil
                ControlNightDesk(
                    macs: macs,
                    selected: mac,
                    line: nightLine(mac),
                    isConnecting: isShowingConnectionProgress,
                    isVisible: isNightRoomVisible,
                    isRefreshing: isRefreshing,
                    otherLiveMacName: otherLiveName,
                    environment: environment,
                    renderer: renderer,
                    onSelect: { deskMacKey = $0.key },
                    onMove: { moved, target in
                        // The first Mac is picked by default; moving another there must not pick it.
                        deskMacKey = mac.key
                        macOrder = ControlMacOrder.moving(moved, to: target, shown: macs.map(\.key),
                                                          order: macOrder.components(separatedBy: "\n").filter { !$0.isEmpty })
                            .joined(separator: "\n")
                    },
                    onAdd: { addMac() },
                    onRefresh: { Task { await refresh() } },
                    onOpenGuide: { guideTopic = !hasPairedMac ? .setup : .controls },
                    onEditScreenSharing: editScreenSharingAction,
                    onHeaderHeightChange: { nightHeaderHeight = $0 }
                )
                .onChange(of: macs.map(\.key), initial: true) { _, keys in rememberOrder(of: keys) }
            }
        }
        .disabled(isBusy)
        .overlay(alignment: .top) {
            VStack(spacing: ControlDesign.gap) { notices }
                .padding(.horizontal, ControlDesign.gutter)
                .padding(.top, max(nightHeaderHeight, macs.count > 1 ? 52 : 34) + 12)
        }
        .onChange(of: isLive) { _, live in if live { deskMacKey = deskMacs.first(where: \.isLive)?.key ?? "" } }
    }

    private func nightLine(_ mac: ControlDesk.Mac) -> LocalizedStringKey {
        if mac.isLive { return "Live, \(stats.fpsText), \(stats.latencyText)" }
        switch mac.status {
        case .offline: return "Offline"
        case .checking: return "Checking…"
        case .unverified: return "Not verified yet"
        case .online where mac.usesSync: return mac.route == "tailscale" ? "Ready over Tailscale" : "Ready on this network"
        case .online: return mac.source == "companion" ? "Ready, Vamp Companion" : "Ready, Screen Sharing"
        }
    }

    // MARK: The featured Mac

    /// The Mac whose session is running behind Home, matched by stable endpoint ID first.
    private var liveHost: DiscoveredHostRow? {
        guard isLive else { return nil }
        if let activeID = coordinator.lastEndpoint?.id,
           let byID = syncHosts.first(where: { $0.endpoint.id == activeID || $0.id == activeID }) {
            return byID
        }
        return nil
    }
    /// Live: the live Mac (or none, when it was added by address and isn't listed). Otherwise the first Mac.
    private var heroSync: DiscoveredHostRow? {
        if isLive { return liveHost }
        if hasPages || isLaptop, let staged = syncHosts.first(where: { $0.id == stagedHostID }) { return staged }
        if hasPages || isLaptop, savedScreenSharingHosts.contains(where: { $0.id == stagedHostID }) { return nil }
        return syncHosts.first
    }
    private var heroScreenSharing: SavedScreenSharingHost? {
        guard !isLive && heroSync == nil else { return nil }
        if hasPages || isLaptop, let staged = savedScreenSharingHosts.first(where: { $0.id == stagedHostID }) { return staged }
        return savedScreenSharingHosts.first
    }
    private var heroNearbyScreenSharing: DiscoveredRFBHost? {
        guard !isLive && heroSync == nil && heroScreenSharing == nil else { return nil }
        return nearbyScreenSharingHosts.first
    }
    private var heroCompanion: BeetCodeRemoteSessionViewModel.SavedAssistant? {
        !isLive && heroSync == nil && heroScreenSharing == nil && heroNearbyScreenSharing == nil ? companion.savedAssistants.first : nil
    }
    private var otherSync: [DiscoveredHostRow] { syncHosts.filter { $0.id != heroSync?.id } }
    private var otherScreenSharing: [SavedScreenSharingHost] { savedScreenSharingHosts.filter { $0.id != heroScreenSharing?.id } }
    private var otherNearbyScreenSharing: [DiscoveredRFBHost] {
        nearbyScreenSharingHosts.filter { $0.id != heroNearbyScreenSharing?.id }
    }
    private var otherCompanions: [BeetCodeRemoteSessionViewModel.SavedAssistant] {
        companion.savedAssistants.filter { $0.id != heroCompanion?.id }
    }

    /// The hero sized so it fits `height`: its screen narrows until card and heading fit above the crease.
    private func hero(fitting height: CGFloat) -> some View {
        // Heading (~26) + card padding and name row (~94) sit around a 16:10 screen.
        let screenHeight = max(height - 120, 120)
        return hero
            .frame(maxWidth: isEmpty && !isLive ? nil : screenHeight * 1.6 + 16)
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var hero: some View {
        if isEmpty && !isLive {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "ls macs", label: "Your Macs")
                if isPaper, !isLaptop {
                    ControlEmptyDesk()
                        .padding(.horizontal, hasPages ? 0 : -ControlDesign.gutter)
                        .padding(.vertical, ControlDesign.section)
                }
                ControlFirstMac(isSearching: isRefreshing, onAdd: { addMac() },
                                onRefresh: { Task { await refresh() } })
            }
            .controlAppear(appeared, delay: 0.08)
        } else {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                ControlPrompt(command: "", label: isLive ? "Live now" : "Your Mac")
                heroCard.disabled(isBusy)
            }
            .controlAppear(appeared, delay: 0.08)
        }
    }

    private var heroName: String {
        if let heroSync { return heroSync.title }
        if isLive { return coordinator.connectedHostName ?? String(localized: "Your Mac") }
        if let heroScreenSharing { return heroScreenSharing.displayName }
        if let heroNearbyScreenSharing { return heroNearbyScreenSharing.displayName }
        return heroCompanion.map(companionName) ?? ""
    }

    @ViewBuilder private var heroCard: some View {
        if let host = heroSync {
            ControlScreenCard(name: host.title, source: "sync", route: isTailscale(host) ? "tailscale" : "local",
                              status: syncStatus(host), isLive: isLive, renderer: renderer,
                              onPrimary: { isLive ? openSession() : connect(host) }, onEnd: closeSession,
                              thumbnail: thumbnails.images[host.id])
                .contextMenu { syncMenu(host) }
        } else if isLive {
            ControlScreenCard(name: heroName, source: "sync", route: "private", status: .online, isLive: true,
                              renderer: renderer, onPrimary: openSession, onEnd: closeSession)
        } else if let saved = heroScreenSharing {
            ControlScreenCard(name: saved.displayName, source: "screen sharing",
                              route: screenSharingRoute(saved), status: screenSharingStatus(saved),
                              isLive: false, renderer: renderer,
                              onPrimary: { connectScreenSharing(saved) }, onEnd: {},
                              thumbnail: thumbnails.images[saved.id])
                .contextMenu { screenSharingMenu(saved) }
        } else if let nearby = heroNearbyScreenSharing {
            ControlScreenCard(name: nearby.displayName, source: "screen sharing",
                              route: "local", status: .online, isLive: false, renderer: renderer,
                              onPrimary: { connectNearbyScreenSharing(nearby) }, onEnd: {})
        } else if let saved = heroCompanion {
            ControlScreenCard(name: companionName(saved), source: "companion",
                              route: saved.connectionKind == .tailscale ? "tailscale" : "private",
                              status: companionStatus(saved), isLive: false, renderer: renderer,
                              onPrimary: { connectCompanion(saved) }, onEnd: {})
                .contextMenu { Button("Forget Mac", systemImage: "trash", role: .destructive) { pendingForget = saved } }
        }
    }

    // MARK: $ ls macs

    @ViewBuilder private var otherMacs: some View {
        if !isEmpty {
            let moreCount = otherSync.count + otherScreenSharing.count + otherNearbyScreenSharing.count + otherCompanions.count
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                if moreCount > 0 {
                    HStack(alignment: .firstTextBaseline) {
                        ControlPrompt(command: "", label: "More Macs · \(moreCount)")
                        Spacer(minLength: ControlDesign.gap)
                        Button(isRefreshing ? "Looking…" : "Look nearby") { Task { await refresh() } }
                            .font(.footnote.weight(.semibold)).foregroundStyle(ControlDesign.secondary)
                            .buttonStyle(.plain)
                            .disabled(isRefreshing)
                            .padding(.trailing, ControlDesign.inset)
                    }
                    .transaction { $0.animation = nil }
                    VStack(spacing: 0) {
                        ForEach(Array(otherSync.enumerated()), id: \.element.id) { index, host in
                            syncRow(host)
                                .overlay(alignment: .top) {
                                    if index > 0 { ControlRule().padding(.leading, ControlMacRow.textLeading) }
                                }
                        }
                        ForEach(Array(otherScreenSharing.enumerated()), id: \.element.id) { index, saved in
                            screenSharingRow(saved)
                                .overlay(alignment: .top) {
                                    if index > 0 || !otherSync.isEmpty { ControlRule().padding(.leading, ControlMacRow.textLeading) }
                                }
                        }
                        ForEach(Array(otherNearbyScreenSharing.enumerated()), id: \.element.id) { index, nearby in
                            nearbyScreenSharingRow(nearby)
                                .overlay(alignment: .top) {
                                    if index > 0 || !otherSync.isEmpty || !otherScreenSharing.isEmpty {
                                        ControlRule().padding(.leading, ControlMacRow.textLeading)
                                    }
                                }
                        }
                        ForEach(Array(otherCompanions.enumerated()), id: \.element.id) { index, saved in
                            companionRow(saved)
                                .overlay(alignment: .top) {
                                    if index > 0 || !otherSync.isEmpty || !otherScreenSharing.isEmpty || !otherNearbyScreenSharing.isEmpty {
                                        ControlRule().padding(.leading, ControlMacRow.textLeading)
                                    }
                                }
                        }
                    }
                    .transaction { $0.animation = nil }
                    .clipShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
                    .controlGlass()
                    .disabled(isBusy)
                }
                ControlAddRow { addMac() }
                    .disabled(isBusy)
            }
            .controlAppear(appeared, delay: 0.12)
        }
    }

    /// Two-page library: every Mac, the one on the stage marked. A row stages its Mac; the
    /// stage connects. Companion Macs still connect from their row.
    @ViewBuilder private var allMacs: some View {
        if !isEmpty {
            VStack(alignment: .leading, spacing: ControlDesign.gap) {
                HStack(alignment: .firstTextBaseline) {
                    ControlPrompt(command: "ls macs", label: "Your Macs · \(macCount)")
                    Spacer(minLength: ControlDesign.gap)
                    Button(isRefreshing ? "Looking…" : "Look nearby") { Task { await refresh() } }
                        .font(.footnote.weight(.semibold)).foregroundStyle(ControlDesign.secondary)
                        .buttonStyle(.plain)
                        .disabled(isRefreshing)
                        .padding(.trailing, ControlDesign.inset)
                }
                .transaction { $0.animation = nil }
                VStack(spacing: 0) {
                    ForEach(Array(syncHosts.enumerated()), id: \.element.id) { index, host in
                        let isStaged = host.id == heroSync?.id
                        ControlMacRow(name: host.title, source: "sync", route: isTailscale(host) ? "tailscale" : "local",
                                      status: syncStatus(host), thumbnail: thumbnails.images[host.id],
                                      isStaged: isStaged, isLive: isStaged && isLive) {
                            AppHaptics.selection()
                            stagedHostID = host.id
                        }
                        .contextMenu { syncMenu(host) }
                        .overlay(alignment: .top) {
                            if index > 0 { ControlRule().padding(.leading, ControlMacRow.textLeading) }
                        }
                    }
                    ForEach(Array(savedScreenSharingHosts.enumerated()), id: \.element.id) { index, saved in
                        let isStaged = saved.id == heroScreenSharing?.id
                        ControlMacRow(name: saved.displayName, source: "screen sharing",
                                      route: screenSharingRoute(saved), status: screenSharingStatus(saved),
                                      thumbnail: thumbnails.images[saved.id], isStaged: isStaged) {
                            AppHaptics.selection()
                            stagedHostID = saved.id
                        }
                        .contextMenu { screenSharingMenu(saved) }
                        .overlay(alignment: .top) {
                            if index > 0 || !syncHosts.isEmpty { ControlRule().padding(.leading, ControlMacRow.textLeading) }
                        }
                    }
                    ForEach(Array(nearbyScreenSharingHosts.enumerated()), id: \.element.id) { index, nearby in
                        nearbyScreenSharingRow(nearby)
                            .overlay(alignment: .top) {
                                if index > 0 || !syncHosts.isEmpty || !savedScreenSharingHosts.isEmpty {
                                    ControlRule().padding(.leading, ControlMacRow.textLeading)
                                }
                            }
                    }
                    ForEach(Array(otherCompanions.enumerated()), id: \.element.id) { index, saved in
                        companionRow(saved)
                            .overlay(alignment: .top) {
                                if index > 0 || !syncHosts.isEmpty || !savedScreenSharingHosts.isEmpty || !nearbyScreenSharingHosts.isEmpty {
                                    ControlRule().padding(.leading, ControlMacRow.textLeading)
                                }
                            }
                    }
                }
                .transaction { $0.animation = nil }
                .clipShape(RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
                .controlGlass()
                .disabled(isBusy || isLive)
                ControlAddRow { addMac() }
                    .disabled(isBusy)
            }
            .controlAppear(appeared, delay: 0.12)
        }
    }

    private func syncStatus(_ host: DiscoveredHostRow) -> ControlMacStatus {
        host.endpoint.metadata.appVersion == "unknown" && !host.isSaved ? .unverified : (host.isAvailable ? .online : .offline)
    }

    @ViewBuilder private func syncMenu(_ host: DiscoveredHostRow) -> some View {
        if host.isSaved {
            Button("Remove from Macs", systemImage: "minus.circle", role: .destructive) { askToRemove(host) }
        }
        if !host.isAvailable && !isTailscale(host) {
            Button("Wake Mac", systemImage: "sun.max") { wake(host) }
        }
    }

    /// Store builds stop new sessions once the free daily minutes are used; website builds are never gated.
    private var allowsNewSession: Bool {
        !StreamingUnlockStore.isEnforced || unlock.isEffectivelyUnlocked || usage.hasTimeRemaining
    }

    private func connectCompanion(_ saved: BeetCodeRemoteSessionViewModel.SavedAssistant) {
        guard allowsNewSession else {
            showsPaywall = true
            return
        }
        connectionTask?.cancel()
        companion.cancelConnectionAttempt()
        connectionTask = Task {
            await coordinator.endSession()
            guard !Task.isCancelled else { return }
            await companion.reconnect(saved)
        }
    }

    private func syncRow(_ host: DiscoveredHostRow) -> some View {
        ControlMacRow(name: host.title, source: "sync", route: isTailscale(host) ? "tailscale" : "local",
                      status: syncStatus(host), thumbnail: thumbnails.images[host.id]) { connect(host) }
            .contextMenu { syncMenu(host) }
    }

    private func screenSharingRow(_ saved: SavedScreenSharingHost) -> some View {
        ControlMacRow(name: saved.displayName, source: "screen sharing",
                      route: screenSharingRoute(saved), status: screenSharingStatus(saved),
                      thumbnail: thumbnails.images[saved.id]) {
            connectScreenSharing(saved)
        }
        .contextMenu { screenSharingMenu(saved) }
    }

    private func nearbyScreenSharingRow(_ nearby: DiscoveredRFBHost) -> some View {
        ControlMacRow(name: nearby.displayName, source: "screen sharing",
                      route: "nearby", status: .online) {
            connectNearbyScreenSharing(nearby)
        }
    }

    private func screenSharingRoute(_ saved: SavedScreenSharingHost) -> LocalizedStringKey {
        if saved.usesSSHTunnel { return "ssh tunnel" }
        if saved.isTailscale { return "tailscale" }
        if saved.isLoopbackTunnel { return "tunnel" }
        return "local"
    }

    private func screenSharingStatus(_ saved: SavedScreenSharingHost) -> ControlMacStatus {
        if screenSharing.isReachableLocally(saved) || saved.isTailscale || saved.isLoopbackTunnel || saved.usesSSHTunnel {
            return .online
        }
        return .offline
    }

    @ViewBuilder private func screenSharingMenu(_ saved: SavedScreenSharingHost) -> some View {
        Button("Edit Connection & Credentials", systemImage: "slider.horizontal.3") {
            let target = screenSharing.resolvedConnectTarget(for: saved)
            pendingScreenSharingAuth = PendingScreenSharingAuth(
                host: saved,
                hostname: target.hostname,
                port: target.port,
                initialPassword: screenSharing.savedPassword(for: saved.id) ?? "",
                isEditingSaved: true
            )
        }
        Button("Forget Mac", systemImage: "trash", role: .destructive) {
            pendingForgetScreenSharing = saved
        }
    }

    private func connectScreenSharing(_ saved: SavedScreenSharingHost, passwordOverride: String? = nil) {
        guard allowsNewSession else {
            showsPaywall = true
            return
        }
        let target = screenSharing.resolvedConnectTarget(for: saved)
        let password = passwordOverride ?? screenSharing.savedPassword(for: saved.id) ?? ""

        let missingSSHPassword = saved.usesSSHTunnel
            && saved.sshTunnel?.usePublicKeyAuth == false
            && (SSHTunnelKeyStore.loadSSHPassword(for: saved.id) ?? "").isEmpty

        let needsPrompt: Bool
        switch saved.authMode {
        case .macAccount:
            needsPrompt = saved.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || missingSSHPassword
        case .vncPassword:
            needsPrompt = password.isEmpty || missingSSHPassword
        case .none:
            needsPrompt = missingSSHPassword
        }

        if needsPrompt {
            pendingScreenSharingAuth = PendingScreenSharingAuth(
                host: saved,
                hostname: target.hostname,
                port: target.port,
                initialPassword: password,
                isEditingSaved: true
            )
            return
        }

        connectionTask?.cancel()
        companion.disconnect()
        notice = nil
        AppHaptics.impact(.light)
        let creds = RFBCredentials(authMode: saved.authMode, username: saved.username, password: password)
        activeScreenSharing = ActiveScreenSharingSession(
            host: saved,
            hostname: target.hostname,
            port: target.port,
            credentials: creds
        )
        Task { await coordinator.endSession() }
        destination = .screenSharing
    }

    private func connectNearbyScreenSharing(_ nearby: DiscoveredRFBHost) {
        unhideMac(nearby.displayName)
        let draft = SavedScreenSharingHost(
            displayName: nearby.displayName,
            hostname: nearby.connectHost,
            port: nearby.port,
            username: "",
            authMode: .macAccount,
            remembersPassword: true,
            bonjourServiceName: nearby.displayName
        )
        pendingScreenSharingAuth = PendingScreenSharingAuth(
            host: draft,
            hostname: nearby.connectHost,
            port: nearby.port,
            initialPassword: ""
        )
    }

    private var deepLinkConfirmationMessage: String {
        switch pendingDeepLinkConfirmation {
        case .syncAddress(let address):
            return String(localized: "Connect to Vamp Sync at \(address)?")
        case .sleepComputer(let name):
            return String(localized: "Put \(name?.isEmpty == false ? name! : "your Mac") to sleep?")
        case .lockComputer(let name):
            return String(localized: "Lock \(name?.isEmpty == false ? name! : "your Mac")?")
        default:
            return String(localized: "Run this action from the link?")
        }
    }

    private func handlePendingDeepLinkIfUnlocked() {
        guard !appLock.isLocked else { return }
        let needsConfirmation = deepLinkRouter.pendingRequiresConfirmation
        guard let request = deepLinkRouter.consume() else { return }
        if needsConfirmation {
            pendingDeepLinkConfirmation = request
            showsDeepLinkConfirmation = true
            return
        }
        executeDeepLink(request)
    }

    private func executeDeepLink(_ request: ControlDeepLinkRouter.Request) {
        switch request {
        case .openActiveSession:
            if isLive {
                openSession()
            } else if coordinator.appStreamingOnlySession && coordinator.activeSessionID != nil {
                destination = .apps
            }

        case .connectByID(let id):
            if let syncHost = syncHosts.first(where: { $0.id == id }) {
                connect(syncHost)
            } else if let vncHost = savedScreenSharingHosts.first(where: { $0.id == id }) {
                connectScreenSharing(vncHost)
            } else {
                notice = String(localized: "Couldn’t find that saved Mac.")
            }

        case .connectByName(let name):
            if let syncHost = syncHosts.first(where: { $0.title.localizedCaseInsensitiveContains(name) }) {
                connect(syncHost)
            } else if let vncHost = savedScreenSharingHosts.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                connectScreenSharing(vncHost)
            } else if let nearby = nearbyScreenSharingHosts.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                connectNearbyScreenSharing(nearby)
            } else {
                notice = String(localized: "No Mac named “\(name)” was found.")
            }

        case .screenSharingEndpoint(let hostname, let port, let username, let displayName):
            if let existing = savedScreenSharingHosts.first(where: {
                $0.hostname.caseInsensitiveCompare(hostname) == .orderedSame && $0.port == port
            }) {
                connectScreenSharing(existing)
            } else {
                let draft = SavedScreenSharingHost(
                    displayName: displayName?.isEmpty == false ? displayName! : hostname,
                    hostname: hostname,
                    port: port,
                    username: username ?? "",
                    authMode: (username?.isEmpty == false) ? .macAccount : .macAccount,
                    remembersPassword: true
                )
                pendingScreenSharingAuth = PendingScreenSharingAuth(
                    host: draft,
                    hostname: hostname,
                    port: port,
                    initialPassword: ""
                )
            }

        case .syncAddress(let address):
            if let host = hosts.addManualHost(address: address, scannedFingerprint: nil), !host.isTerminalOnlyHost {
                connect(host)
            }

        case .sleepComputer(let name):
            dispatchPowerShortcut(.sleepMac, computerName: name)

        case .lockComputer(let name):
            dispatchPowerShortcut(.lockScreen, computerName: name)
        }
    }

    private func dispatchPowerShortcut(_ action: ShortcutAction, computerName: String?) {
        let trimmed = computerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if coordinator.phase == .receiving,
           trimmed.isEmpty || (coordinator.connectedHostName?.localizedCaseInsensitiveContains(trimmed) == true) {
            let hostName = coordinator.connectedHostName ?? "your Mac"
            if coordinator.sendShortcut(action) {
                AppHaptics.selection()
                if action == .sleepMac {
                    notice = String(localized: "Put \(hostName) to sleep.")
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(500))
                        closeSession()
                    }
                } else {
                    notice = String(localized: "Locked \(hostName).")
                }
            } else {
                notice = String(localized: "\(hostName) is in View Only mode.")
            }
            return
        }

        let targetHost: DiscoveredHostRow? = {
            if !trimmed.isEmpty {
                return syncHosts.first(where: { !$0.isTerminalOnlyHost && $0.title.localizedCaseInsensitiveContains(trimmed) })
            }
            return syncHosts.first(where: { !$0.isTerminalOnlyHost && $0.isAvailable })
                ?? syncHosts.first(where: { !$0.isTerminalOnlyHost })
        }()

        guard let targetHost else {
            notice = trimmed.isEmpty
                ? String(localized: "No paired Vamp Sync Mac found to control.")
                : String(localized: "No paired Vamp Sync Mac named “\(trimmed)” was found.")
            return
        }
        pendingPostConnectShortcut = action
        connect(targetHost)
    }

    private func companionRow(_ saved: BeetCodeRemoteSessionViewModel.SavedAssistant) -> some View {
        ControlMacRow(name: companionName(saved), source: "companion",
                      route: saved.connectionKind == .tailscale ? "tailscale" : "private",
                      status: companionStatus(saved)) { connectCompanion(saved) }
            .contextMenu {
                Button("Forget Mac", systemImage: "trash", role: .destructive) { pendingForget = saved }
            }
    }

    private func companionName(_ saved: BeetCodeRemoteSessionViewModel.SavedAssistant) -> String {
        if saved.hasGenericDisplayName || saved.displayName == "Vamp Companion" {
            return URLComponents(string: saved.address)?.host ?? saved.displayName
        }
        return saved.displayName
    }

    private func companionStatus(_ saved: BeetCodeRemoteSessionViewModel.SavedAssistant) -> ControlMacStatus {
        switch companion.availabilityByAddress[saved.address] {
        case .reachable: .online
        case .unavailable: .offline
        default: .checking
        }
    }

    private func isTailscale(_ host: DiscoveredHostRow) -> Bool {
        StorePrivateNetworkConnectionPolicy.isTailscaleHost(host.endpoint.hostname)
    }

    // MARK: Actions

    /// One of the Mac's apps, or all of them when `app` is nil.
    private func openApp(_ app: ControlAppShelf.App?, on host: DiscoveredHostRow) {
        if let app { recentApps = AppStreamAppShortlists.promoting(app.id, in: recentApps) }
        if host.id == liveHost?.id {
            guard coordinator.negotiatedCapabilities?.supportsAppStreaming == true else { return openSession() }
            AppHaptics.selection()
            appStream.launchWhenListed = app?.id
            openApps()
        } else {
            connect(host, toApps: true, app: app?.id)
        }
    }

    private func rememberApps(_ list: [RemoteApplication], for hostID: UUID) {
        appShelf.record(list, recentIDs: AppStreamAppShortlists.decode(recentApps), for: hostID)
    }

    private func connect(_ host: DiscoveredHostRow, toApps: Bool = false, app: String? = nil) {
        guard !host.isTerminalOnlyHost else { return }
        guard allowsNewSession else {
            pendingPostConnectShortcut = nil
            appStream.launchWhenListed = nil
            showsPaywall = true
            return
        }
        connectionTask?.cancel()
        postConnectTask?.cancel()
        postConnectTask = nil
        companion.disconnect()
        notice = nil
        unhideMac(host.title)
        AppHaptics.impact(.light)
        connectionTask = Task {
            if coordinator.phase != .idle { await coordinator.endSession() }
            guard !Task.isCancelled else {
                startsWithApps = false
                appStream.launchWhenListed = nil
                return
            }
            startsWithApps = toApps
            appStream.launchWhenListed = toApps ? app : nil
            connectingHost = host
            hosts.connect(to: host)
            await coordinator.connect(to: host.endpoint, qualityPreset: environment.effectivePreferredQualityPreset)
        }
    }

    private func cancelConnection() {
        connectionTask?.cancel()
        postConnectTask?.cancel()
        postConnectTask = nil
        pendingPostConnectShortcut = nil
        startsWithApps = false
        appStream.launchWhenListed = nil
        companion.cancelConnectionAttempt()
        notice = nil
        if connectingHost != nil || coordinator.pendingHostConfirmation != nil {
            connectingHost = nil
            Task { await coordinator.endSession() }
        }
    }

    /// Add a Mac: beside the list on an open Duo held like a book, a sheet everywhere else.
    private func addMac(_ preferred: ControlMacSource? = nil) {
        preferredAddMacSource = preferred
        if fold?.isVertical == true { addsMacOnPage = true } else { showsAddMac = true }
    }

    private func presentPairedCompanion() {
        if companion.session != nil { destination = .companion }
    }

    private func openSession() {
        AppHaptics.selection()
        restoresDesktop = false
        destination = .sync
    }

    /// Back to Home with the session still running; the live preview card brings it back.
    private func minimizeSession() {
        destination = nil
    }

    private var switchableMacs: [ControlMacSwitchOption] {
        var options: [ControlMacSwitchOption] = []
        let activeSyncID = destination == .sync ? coordinator.lastEndpoint?.id : nil
        let activeRFBID = destination == .screenSharing ? activeScreenSharing?.host.id : nil

        for host in hosts.hosts where !host.isTerminalOnlyHost {
            options.append(ControlMacSwitchOption(
                id: "sync:\(host.id.uuidString)",
                name: host.title,
                subtitle: "Vamp Sync",
                symbol: "bolt.horizontal.fill",
                isCurrent: activeSyncID == host.endpoint.id
            ))
        }
        for saved in screenSharing.savedHosts {
            options.append(ControlMacSwitchOption(
                id: "rfb:\(saved.id.uuidString)",
                name: saved.displayName,
                subtitle: "Screen Sharing",
                symbol: "desktopcomputer",
                isCurrent: activeRFBID == saved.id
            ))
        }
        return options
    }

    private func switchToMac(_ optionID: String) {
        guard allowsNewSession else {
            showsPaywall = true
            return
        }
        if optionID.hasPrefix("sync:") {
            let hostID = String(optionID.dropFirst("sync:".count))
            guard let target = hosts.hosts.first(where: { $0.id.uuidString == hostID }) else { return }
            activeScreenSharing = nil
            destination = nil
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                connect(target)
            }
        } else if optionID.hasPrefix("rfb:") {
            let uuidString = String(optionID.dropFirst("rfb:".count))
            guard let uuid = UUID(uuidString: uuidString),
                  let target = screenSharing.savedHosts.first(where: { $0.id == uuid }) else { return }
            destination = nil
            activeScreenSharing = nil
            Task { @MainActor in
                if coordinator.phase != .idle { await coordinator.endSession() }
                try? await Task.sleep(for: .milliseconds(160))
                connectScreenSharing(target)
            }
        }
    }

    private func configurePictureInPicture() {
        environment.pictureInPictureStateProvider = { [weak pictureInPicture] in
            guard let pictureInPicture else { return (false, false, false) }
            return (pictureInPicture.isActive, pictureInPicture.isStarting, pictureInPicture.canAutoStartNow)
        }
        pictureInPicture.onRestoreUserInterface = { completion in
            if destination == nil, isLive {
                restoresDesktop = false
                destination = .sync
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    completion()
                }
            } else {
                completion()
            }
        }
        pictureInPicture.onDidStart = {
            pipQualityTask?.cancel()
            // Debounce by 2.5 s so a quick peek away doesn't consume the host's 10 s quality cooldown.
            pipQualityTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(2500))
                guard !Task.isCancelled, pictureInPicture.isActive else { return }
                coordinator.setTemporaryQualityOverride(.performance, reason: "pip_active")
            }
        }
        pictureInPicture.onDidStop = {
            pipQualityTask?.cancel()
            pipQualityTask = nil
            coordinator.setTemporaryQualityOverride(nil, reason: "pip_stopped")
            environment.handlePictureInPictureDidStop()
        }
        syncPictureInPictureEligibility()
    }

    private func syncPictureInPictureEligibility() {
        // When AppStreamBrowserView owns the active stream (.apps), it updates eligibility from
        // its own renderer. For desktop (.sync) and minimized Home, ControlHomeView owns it.
        guard destination != .apps else { return }
        pictureInPicture.updateAutoStartEligibility(
            userPreferenceEnabled: autoStartPiP && destination == .sync,
            appLockEnabled: appLock.isEnabled || appLock.isLocked,
            hostLocked: coordinator.hostLockState == .lockedOrLoginWindow,
            hasDecodedFrame: renderer.hasDecodedFrame && coordinator.phase == .receiving
        )
    }

    private func closeSession() {
        postConnectTask?.cancel()
        postConnectTask = nil
        pendingPostConnectShortcut = nil
        pipQualityTask?.cancel()
        pipQualityTask = nil
        lastThumbnailBufferToken = nil
        pictureInPicture.detach()
        usage.stopSession()
        destination = nil
        activeScreenSharing = nil
        savedDesktopDisplayID = nil
        savedDesktopLayout = nil
        companion.disconnect()
        Task { await coordinator.endSession() }
    }

    /// Desktop → app windows, from the session's Apps control. The same session carries both.
    private func openApps() {
        let layoutVM = environment.displayLayoutViewModel
        if !layoutVM.displays.isEmpty {
            savedDesktopLayout = layoutVM.layout
        }
        savedDesktopDisplayID = layoutVM.hostSelectedDisplayID
            ?? layoutVM.selectedDisplayID
            ?? layoutVM.primaryDisplay?.id
        restoresDesktop = false
        destination = .apps
    }

    /// App windows → desktop when the Mac also offers its desktop; otherwise leaving ends the session.
    private func leaveApps() {
        guard let capabilities = coordinator.negotiatedCapabilities,
              capabilities.supportsMultiDisplay, !coordinator.appStreamingOnlySession else {
            closeSession()
            return
        }
        if let savedDisplayID = savedDesktopDisplayID,
           environment.displayLayoutViewModel.layout?.display(withID: savedDisplayID) == nil,
           let savedLayout = savedDesktopLayout {
            environment.displayLayoutViewModel.update(layout: savedLayout)
        }
        restoresDesktop = true
        destination = .sync
    }

    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        screenSharing.refresh()
        async let syncRefresh: () = hosts.refresh()
        async let companionRefresh: () = companion.refreshAvailability()
        _ = await (syncRefresh, companionRefresh)
    }

    private func wake(_ host: DiscoveredHostRow) {
        guard !isTailscale(host) else { return }
        if host.endpoint.metadata.magicWakeCapable == false {
            notice = String(localized: "This Mac can’t wake directly over Wi-Fi. Wake it locally, use Ethernet, or enable Keep Mac Awake in Vamp Sync.")
            return
        }
        connectionTask = Task {
            let outcome = await WakeCoordinator().wake(macAddress: host.endpoint.metadata.macAddress,
                bonjourServiceName: host.endpoint.bonjourServiceName, targetHost: host.endpoint.hostname,
                wakeSupported: host.endpoint.metadata.wakeSupported)
            notice = outcome.userMessage.replacingOccurrences(of: "Vamp Host", with: "Vamp Sync")
            await hosts.refresh()
        }
    }
}

// MARK: - Pieces

/// `key   value` — one line of `vamp status`.
private struct ControlKeyRow<Value: View>: View {
    let key: String
    @ViewBuilder var value: Value
    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: key).foregroundStyle(ControlDesign.secondary)
                .frame(width: 96, alignment: .leading)
            HStack(spacing: ControlDesign.gap) { value }
                .foregroundStyle(ControlDesign.ink)
            Spacer(minLength: 0)
        }
        .font(.body)
        .lineLimit(1)
        .frame(minHeight: ControlDesign.lineHeight)
    }
}

/// The stage page's choices for the next session. They are the Settings tab's own settings,
/// so changing one here changes it there.
private struct ControlSessionSetup: View {
    @ObservedObject var environment: ClientAppEnvironment

    var body: some View {
        ControlConfigSection(command: "config stream", label: "Next session") {
            ControlChoiceRow(key: "Quality", selection: $environment.preferredQualityPreset,
                             options: [(.performance, "Eco"), (.balanced, "Balanced"),
                                       (.quality, "Sharp"), (.ultra, "Full")])
            ControlRule()
            Toggle("View only", isOn: $environment.prefersViewOnly)
        }
        .toggleStyle(ControlSwitchStyle())
    }
}

/// What folding does, said once on an open Duo's stage page.
private struct ControlFoldTip: View {
    var body: some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: "laptopcomputer")
                .font(.title3).foregroundStyle(ControlDesign.ink)
                .frame(width: 44, height: 44)
                .background(ControlDesign.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                ControlMono(text: "Fold it halfway", size: 10.5)
                Text("In a session, your Mac’s screen takes one side and a trackpad the other.")
                    .font(.subheadline).foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
        .accessibilityElement(children: .combine)
    }
}

/// Hairline between terminal lines inside one glass block.
struct ControlRule: View {
    @Environment(\.isPaper) private var isPaper
    var body: some View {
        Rectangle().fill(isPaper ? ControlPaper.rule : ControlDesign.line).frame(height: isPaper ? 1 : 0.5)
    }
}

enum ControlMacStatus {
    case online, offline, checking, unverified
    var title: LocalizedStringKey {
        switch self {
        case .online: "ready"
        case .offline: "offline"
        case .checking: "checking…"
        case .unverified: "not verified"
        }
    }
    var tint: Color {
        switch self {
        case .online: ControlDesign.available
        case .unverified: ControlDesign.caution
        case .offline, .checking: ControlDesign.secondary.opacity(0.55)
        }
    }
}

/// One Mac, one line: `● studio-mac   sync · local   connect →`. The whole line is the button.
private struct ControlMacRow: View {
    let name: String
    let source: LocalizedStringKey
    let route: LocalizedStringKey
    let status: ControlMacStatus
    /// The last frame of this run's session with the Mac, if any.
    var thumbnail: UIImage?
    /// Two-page library: this Mac is on the stage, so the row shows that instead of Connect.
    var isStaged: Bool?
    var isLive = false
    let action: () -> Void

    /// Where the name starts inside the list; dividers start here too.
    static let textLeading = ControlDesign.inset + 8 + ControlDesign.gap

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var verb: LocalizedStringKey { status == .offline ? "Retry" : "Connect" }

    var body: some View {
        Button(action: action) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: ControlDesign.gap) {
                        rowHeader
                        rowTrailing
                            .padding(.leading, 20)
                    }
                } else {
                    HStack(spacing: ControlDesign.stack) {
                        rowHeader
                        Spacer(minLength: ControlDesign.gap)
                        rowTrailing
                    }
                }
            }
            .padding(.horizontal, ControlDesign.inset)
            .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? ControlDesign.stack : 0)
            .frame(minHeight: ControlDesign.rowHeight)
            .background { if isStaged == true { ControlDesign.ink.opacity(0.07) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlRowPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(name), \(Text(source)), \(Text(route))"))
        .accessibilityValue(isLive ? Text("live") : Text(status.title))
        .accessibilityHint(isStaged == nil ? (status == .offline ? "Tries to connect again" : "Connects to this Mac")
                                           : "Shows this Mac beside the list")
        .accessibilityAddTraits(isStaged == true ? [.isButton, .isSelected] : .isButton)
    }

    private var rowHeader: some View {
        HStack(spacing: ControlDesign.stack) {
            ControlPulseDot(color: status.tint, isLive: false)
                .frame(width: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).font(.body.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                Text("\(Text(source)) · \(status == .online ? Text(route) : Text(status.title))")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
            }
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
            .opacity(status == .offline ? 0.8 : 1)
        }
    }

    private var rowTrailing: some View {
        HStack(spacing: ControlDesign.gap) {
            if let thumbnail, !dynamicTypeSize.isAccessibilitySize {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                Color.black
                    .overlay { Image(uiImage: thumbnail).resizable().aspectRatio(contentMode: .fill) }
                    .frame(width: 52, height: 33)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Color.white.opacity(0.12)) }
                    .saturation(status == .offline ? 0.35 : 1)
                    .accessibilityHidden(true)
            }
            if let isStaged {
                Image(systemName: isLive ? "dot.radiowaves.left.and.right" : "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isStaged ? ControlDesign.ink : ControlDesign.secondary.opacity(0.6))
                    .frame(width: 20)
            } else {
                ControlCapsule(title: verb)
            }
        }
    }
}

/// The featured Mac, drawn as its screen: the live picture while a session runs
/// behind Home, a waiting shell prompt otherwise. The whole screen is the button.
private struct ControlScreenCard: View {
    let name: String
    let source: LocalizedStringKey
    let route: LocalizedStringKey
    let status: ControlMacStatus
    let isLive: Bool
    @ObservedObject var renderer: VideoRendererViewModel
    let onPrimary: () -> Void
    let onEnd: () -> Void
    /// The last frame of this run's session with the Mac, shown while no session runs.
    var thumbnail: UIImage?

    /// `Mac M4` → `mac-m4`, the way a shell would name it.
    static func slug(_ name: String) -> String { name.lowercased().replacingOccurrences(of: " ", with: "-") }

    /// The live picture keeps the stream's own shape; the waiting screen is a 16:10 display.
    private var aspect: CGFloat {
        guard isLive, let size = renderer.frameSize, size.height > 0 else { return 16 / 10 }
        return size.width / size.height
    }
    /// Concentric with the card: card radius minus its 8 pt padding.
    private let screen = RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onPrimary) {
                // Full card width. A portrait stream stays its own shape, centred on the glass,
                // and never grows taller than a little more than the card is wide.
                Color.clear
                    .aspectRatio(max(aspect, 0.9), contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .overlay {
                        display
                            .aspectRatio(aspect, contentMode: .fit)
                            .clipShape(screen)
                            .overlay { screen.strokeBorder(Color.white.opacity(0.1)) }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(ControlPressStyle())
            .accessibilityLabel(isLive ? Text("Open \(name)") : Text("Connect to \(name)"))

            let titleBlock = VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).font(.title3.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                HStack(spacing: ControlDesign.gap) {
                    ControlPulseDot(color: isLive ? ControlDesign.available : status.tint, isLive: isLive)
                        .frame(width: 8)
                    // The dot carries readiness; the words say where, or what's wrong.
                    Text("\(Text(source)) · \(isLive ? Text("live") : status == .online ? Text(route) : Text(status.title))")
                }
                .font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
            }

            let actionButtons = HStack(spacing: ControlDesign.gap) {
                if isLive {
                    Button(action: onEnd) {
                        ControlCapsule(title: "End", style: .end, height: ControlDesign.minTouchTarget)
                    }
                    .buttonStyle(ControlPressStyle())
                    .accessibilityLabel("End session")
                }
                ControlPrimaryButton(title: isLive ? "Open" : status == .offline ? "Retry" : "Connect",
                                     symbol: isLive ? "arrow.up.right" : "arrow.right", action: onPrimary)
            }
            // First pick of the width, or the row offers half of it and "Open" breaks in two.
            .layoutPriority(1)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: ControlDesign.gap) {
                    titleBlock.lineLimit(1)
                    Spacer(minLength: ControlDesign.gap)
                    actionButtons
                }
                VStack(alignment: .leading, spacing: ControlDesign.stack) {
                    titleBlock.fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer(minLength: 0)
                        actionButtons
                    }
                }
            }
            // 8 pt card padding + 8 here puts the name on the shared 16 pt text column.
            .padding(.horizontal, ControlDesign.gap)
            .padding(.top, ControlDesign.stack)
            .padding(.bottom, ControlDesign.gap)
        }
        .padding(ControlDesign.gap)
        .controlGlass()
    }

    @ViewBuilder private var display: some View {
        if isLive {
            ZStack {
                Color.black
                VideoFrameRendererView(pixelBuffer: nil, renderer: renderer)
                if !renderer.hasDecodedFrame { ProgressView().tint(.white) }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6) {
                    ControlPulseDot(color: ControlDesign.available, isLive: true)
                    Text(verbatim: "LIVE").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).tracking(1.2)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, ControlDesign.stack - 2).padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(ControlDesign.stack - 2)
            }
        } else if let thumbnail {
            Color.black
                .overlay { Image(uiImage: thumbnail).resizable().aspectRatio(contentMode: .fill) }
                .clipped()
                .saturation(status == .offline ? 0.35 : 1)
                .overlay(alignment: .bottomLeading) {
                    Text(verbatim: "LAST SESSION")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced)).tracking(1.2)
                        .foregroundStyle(.white)
                        .padding(.horizontal, ControlDesign.stack - 2).padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(ControlDesign.stack - 2)
                }
                .accessibilityHidden(true)
        } else {
            idleScreen
        }
    }

    /// A dark display holding a shell that waits for you, whatever the app's appearance.
    private var idleScreen: some View {
        let slug = Self.slug(name)
        let green = Color(hex: 0x3DD07A)
        let isScreenSharing = source == "screen sharing"
        let comment: LocalizedStringKey = switch status {
        case .online: "# \(slug) is ready"
        case .checking: "# looking for \(slug)…"
        case .offline: isScreenSharing ? "# \(slug) is offline · check Screen Sharing on it"
                                       : "# \(slug) is offline · open Vamp Sync on it"
        case .unverified: "# \(slug) isn’t verified yet"
        }
        return ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(hex: 0x1C1C1C), Color(hex: 0x0B0B0B)], startPoint: .top, endPoint: .bottom)
            ControlSymbol().fill(Color.white.opacity(0.06))
                .frame(width: 72, height: 72)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 6) {
                Text(comment).foregroundStyle(status == .online ? green : Color.white.opacity(0.5))
                HStack(spacing: 0) {
                    Text("\(Text(verbatim: "$").foregroundStyle(green)) \(isScreenSharing ? "open vnc://\(slug).local" : "vamp connect \(slug)") ")
                        .foregroundStyle(Color.white.opacity(0.9))
                    ControlCursor()
                }
            }
            .font(.system(.subheadline, design: .monospaced))
            .lineLimit(1).minimumScaleFactor(0.7)
            .padding(ControlDesign.inset)
        }
        .accessibilityHidden(true)
    }
}

/// A blinking block cursor. Still under Reduce Motion and in the background.
private struct ControlCursor: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.55)) { context in
            let on = reduceMotion || scenePhase != .active
                || Int(context.date.timeIntervalSinceReferenceDate / 0.55) % 2 == 0
            Rectangle().fill(Color.white.opacity(0.85)).frame(width: 9, height: 17).opacity(on ? 1 : 0)
        }
        .accessibilityHidden(true)
    }
}

/// First run: one sentence and one obvious next step.
private struct ControlFirstMac: View {
    let isSearching: Bool
    let onAdd: () -> Void
    let onRefresh: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.inset) {
            VStack(alignment: .leading, spacing: 4) {
                Text("No Macs yet").font(.title3.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                Text("Turn on macOS Screen Sharing (no app needed) or open Vamp Sync on your Mac, then add it here.")
                    .font(.subheadline).foregroundStyle(ControlDesign.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            ControlFlowLayout(spacing: ControlDesign.gap, rowSpacing: ControlDesign.gap) {
                ControlPrimaryButton(title: "Add your Mac", symbol: "plus", fillsWidth: false, action: onAdd)
                    .accessibilityIdentifier("control.firstMac")
                Button(action: onRefresh) {
                    ControlCapsule(title: isSearching ? "Looking…" : "Look nearby", height: ControlDesign.minTouchTarget)
                }
                .buttonStyle(ControlPressStyle())
                .disabled(isSearching)
            }
        }
        .padding(ControlDesign.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlGlass()
    }
}

/// `+ add a mac`, drawn like a pending line: dashed, quiet, always last.
private struct ControlAddRow: View {
    let action: () -> Void
    @Environment(\.isPaper) private var isPaper
    var body: some View {
        Button(action: action) {
            // Same slot as a Mac row's dot, so "add a mac" starts where the Mac names do.
            HStack(spacing: ControlDesign.stack) {
                Image(systemName: "plus").font(.subheadline.weight(.bold))
                    .foregroundStyle(ControlDesign.endInk).frame(width: 8)
                Text("Add a Mac").foregroundStyle(ControlDesign.ink)
            }
                .font(.body.weight(.semibold))
                .padding(.horizontal, ControlDesign.inset)
                .frame(maxWidth: .infinity, minHeight: ControlDesign.lineHeight, alignment: .leading)
                .overlay {
                    RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous)
                        .strokeBorder(isPaper ? ControlPaper.ink : ControlDesign.line, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(ControlPressStyle())
        .accessibilityLabel("Add a Mac")
        .accessibilityHint("Add a Mac via built-in Screen Sharing or Vamp Sync")
        .accessibilityIdentifier("control.addMac")
    }
}

struct ControlPrivacyFootnote: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.shield").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ControlDesign.secondary)
            ControlMono(text: "Private · peer approved · no relay")
        }
        .accessibilityElement(children: .combine)
    }
}

struct ControlNotice: View {
    let message: String
    var onDismiss: (() -> Void)?
    @Environment(\.isNight) private var isNight
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ControlDesign.stack) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(ControlDesign.caution)
            Text(message).font(.subheadline).foregroundStyle(ControlDesign.ink)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button("Dismiss", systemImage: "xmark", action: onDismiss).labelStyle(.iconOnly)
                    .font(.footnote.weight(.semibold)).foregroundStyle(ControlDesign.secondary)
                    .frame(minWidth: ControlDesign.minTouchTarget, minHeight: ControlDesign.minTouchTarget)
                    .contentShape(Rectangle())
            }
        }
        .padding(.leading, ControlDesign.inset).padding(.trailing, ControlDesign.gap).padding(.vertical, ControlDesign.stack)
        .frame(maxWidth: .infinity, alignment: .leading)
        // In Night it lies over a Mac's picture, which clear glass alone would show behind the words.
        .background(.black.opacity(isNight ? 0.76 : 0), in: RoundedRectangle(cornerRadius: ControlDesign.radius, style: .continuous))
        .controlGlass()
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

struct ControlConnectionProgress: View {
    let name: String?
    let fingerprint: String?
    var isApproved = false
    /// This Mac has approved this device before.
    var isKnown = false
    /// The Mac has the request. Before that there is nothing on it to approve.
    var awaitsAnswer = false
    /// Pairing is paused for the user to verify the Mac (or accept an older Vamp Sync).
    var hostConfirmation: PendingHostConfirmation? = nil
    var usesOlderSync = false
    var onConfirmHost: () -> Void = {}
    let onCancel: () -> Void

    @State private var isSlow = false

    /// A Mac that knows this device answers at once, so it is only asking if the answer takes long.
    private var mayNeedApproval: Bool { awaitsAnswer && (!isKnown || isSlow) }

    private var title: String {
        if let hostConfirmation {
            return hostConfirmation.fingerprint == nil
                ? String(localized: "Older Vamp Sync on this Mac")
                : String(localized: "Is this your Mac?")
        }
        if isApproved { return String(localized: "Approved · starting the stream") }
        return name.map { String(localized: "Connecting to \($0)") } ?? String(localized: "Connecting to your Mac…")
    }

    private var detail: String {
        if let hostConfirmation {
            return hostConfirmation.fingerprint == nil
                ? String(localized: "It can’t prove its identity before pairing. Update Vamp Sync on the Mac, or connect anyway.")
                : String(localized: "Compare this with the Host fingerprint in Vamp Sync on your Mac.")
        }
        if isApproved { return String(localized: "Your Mac accepted this device.") }
        guard name != nil, isSlow || mayNeedApproval else { return String(localized: "Checking your private connection.") }
        if !awaitsAnswer { return String(localized: "No answer yet. It may be asleep or off.") }
        return isKnown ? String(localized: "No answer yet. If it’s locked, unlock it. If it asks, approve this device.")
                       : String(localized: "Approve this device on your Mac.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ControlDesign.stack) {
            HStack(alignment: .top, spacing: ControlDesign.stack) {
                if hostConfirmation == nil {
                    ProgressView().tint(ControlDesign.accent)
                } else {
                    Image(systemName: hostConfirmation?.fingerprint == nil ? "exclamationmark.shield" : "checkmark.shield")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(hostConfirmation?.fingerprint == nil ? ControlDesign.caution : ControlDesign.ink)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text(detail).font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                    .padding(.horizontal, ControlDesign.stack).frame(minHeight: ControlDesign.smallButtonHeight)
                    .background(ControlDesign.ink.opacity(0.07), in: Capsule())
                    .overlay { Capsule().strokeBorder(ControlDesign.line, lineWidth: 0.6) }
                    .fixedSize()
                    .contentShape(Rectangle().inset(by: -6))
            }
            if let hostConfirmation {
                if let hostFingerprint = hostConfirmation.fingerprint {
                    fingerprintBox(label: "This Mac’s fingerprint", value: hostFingerprint, accessibilityLabel: "Mac fingerprint")
                }
                ControlPrimaryButton(title: hostConfirmation.fingerprint == nil ? "Connect anyway" : "It matches",
                                     symbol: hostConfirmation.fingerprint == nil ? "arrow.right" : "checkmark",
                                     fillsWidth: false, action: onConfirmHost)
                    .accessibilityIdentifier("control.confirmHost")
            } else if let fingerprint, !isApproved, mayNeedApproval {
                fingerprintBox(label: "Match on your Mac before approving", value: fingerprint, accessibilityLabel: "Device fingerprint")
            }
            if usesOlderSync, hostConfirmation == nil {
                Text(ClientSessionCoordinator.legacyHostNotice)
                    .font(.footnote).foregroundStyle(ControlDesign.caution)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("control.olderSyncNotice")
            }
        }
        .foregroundStyle(ControlDesign.ink).padding(ControlDesign.inset)
        .frame(maxWidth: ControlDesign.maxWidth).controlGlass(emphasis: .elevated)
        .controlAnimation(.smooth, value: isApproved)
        .controlAnimation(.smooth, value: mayNeedApproval)
        .controlAnimation(.smooth, value: hostConfirmation)
        .task(id: awaitsAnswer) {
            isSlow = false
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { isSlow = true }
        }
    }

    private func fingerprintBox(label: LocalizedStringKey, value: String, accessibilityLabel: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlMono(text: label, size: 9)
            ViewThatFits(in: .horizontal) {
                Text(Self.grouped(value, blocksPerLine: 4))
                    .font(.system(.footnote, design: .monospaced).weight(.medium)).lineSpacing(3)
                    .foregroundStyle(ControlDesign.ink).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                Text(Self.grouped(value, blocksPerLine: 2))
                    .font(.system(.footnote, design: .monospaced).weight(.medium)).lineSpacing(3)
                    .foregroundStyle(ControlDesign.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(value)
        }
        .padding(ControlDesign.stack).frame(maxWidth: .infinity, alignment: .leading)
        .background(ControlDesign.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: ControlDesign.innerRadius, style: .continuous))
    }

    /// Same grouping as Vamp Sync's panel: blocks of 8, four per line (or two per line on narrow viewports).
    static func grouped(_ fingerprint: String, blocksPerLine: Int = 4) -> String {
        let characters = Array(fingerprint)
        let blocks = stride(from: 0, to: characters.count, by: 8).map {
            String(characters[$0..<min($0 + 8, characters.count)])
        }
        let step = max(blocksPerLine, 1)
        return stride(from: 0, to: blocks.count, by: step).map {
            blocks[$0..<min($0 + step, blocks.count)].joined(separator: " ")
        }.joined(separator: "\n")
    }
}

#Preview("Control · First Mac · Light") {
    ScrollView {
        VStack(alignment: .leading, spacing: ControlDesign.section) {
            ControlPrompt(command: "ls macs", label: "Your Macs")
            ControlFirstMac(isSearching: false, onAdd: {}, onRefresh: {})
            ControlPrivacyFootnote()
        }.padding(ControlDesign.gutter)
    }
    .background { ControlBackground() }.fontDesign(.monospaced)
    .tint(ControlDesign.accent).preferredColorScheme(.light)
}

#Preview("Control · Your Macs · Dark") {
    ScrollView {
        VStack(alignment: .leading, spacing: ControlDesign.gap) {
            ControlPrompt(command: "ls macs", label: "Your Macs")
            VStack(spacing: 0) {
                ControlMacRow(name: "Studio Mac", source: "sync", route: "local", status: .online, action: {})
                ControlRule().padding(.leading, ControlMacRow.textLeading)
                ControlMacRow(name: "MacBook Pro", source: "companion", route: "tailscale", status: .offline, action: {})
            }.controlGlass()
            ControlAddRow {}
        }.padding(ControlDesign.gutter)
    }
    .background { ControlBackground() }.fontDesign(.monospaced).preferredColorScheme(.dark)
}

/// The last frame of each Mac's session in this run, for its card. Memory only: a Mac's
/// screen is never written to disk, so after a relaunch the cards show the prompt again
/// until the next session.
@MainActor
final class ControlHostThumbnails: ObservableObject {
    static let shared = ControlHostThumbnails()
    @Published private(set) var images: [UUID: UIImage] = [:]
    nonisolated private static let context = CIContext(options: [.useSoftwareRenderer: false])
    private static let renderQueue = DispatchQueue(label: "com.mesutcy.remotedesktop.control.thumbnails", qos: .utility)
    private var inFlightHostIDs: Set<UUID> = []

    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    func record(_ frame: CVPixelBuffer, for hostID: UUID) {
        guard !inFlightHostIDs.contains(hostID) else { return }
        inFlightHostIDs.insert(hostID)
        let frameBox = UncheckedSendableBox(value: frame)
        Self.renderQueue.async { [weak self] in
            let image = CIImage(cvPixelBuffer: frameBox.value)
            let scale = min(1, 640 / max(image.extent.width, 1))
            let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let cgBox = UncheckedSendableBox(value: Self.context.createCGImage(small, from: small.extent))
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlightHostIDs.remove(hostID)
                if let cg = cgBox.value {
                    self.images[hostID] = UIImage(cgImage: cg)
                }
            }
        }
    }

    func prune(keeping validIDs: Set<UUID>) {
        images = images.filter { validIDs.contains($0.key) }
    }

    func record(_ cgImage: CGImage, for hostID: UUID) {
        guard !inFlightHostIDs.contains(hostID) else { return }
        inFlightHostIDs.insert(hostID)
        let cgInputBox = UncheckedSendableBox(value: cgImage)
        Self.renderQueue.async { [weak self] in
            let ci = CIImage(cgImage: cgInputBox.value)
            let scale = min(1, 640 / max(ci.extent.width, 1))
            let small = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let scaledBox = UncheckedSendableBox(value: Self.context.createCGImage(small, from: small.extent) ?? cgInputBox.value)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlightHostIDs.remove(hostID)
                self.images[hostID] = UIImage(cgImage: scaledBox.value)
            }
        }
    }

    #if SCREENSHOTS
    /// Screenshot builds only: each Mac shows a fictional desktop from `-VampSampleThumbnails`
    /// (comma-separated paths), so store images never carry a real screen.
    func seedSamples(for ids: [UUID]) {
        let paths = (UserDefaults.standard.string(forKey: "VampSampleThumbnails") ?? "").split(separator: ",")
        let samples = paths.compactMap { UIImage(contentsOfFile: String($0)) }
        guard !samples.isEmpty else { return }
        for (index, id) in ids.enumerated() where images[id] == nil { images[id] = samples[index % samples.count] }
    }
    #endif
}
