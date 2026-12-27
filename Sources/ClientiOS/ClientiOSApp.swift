import Combine
import SwiftUI
import SharedUI

extension View {
    @ViewBuilder
    func onChangeCompat<Value: Equatable>(
        of value: Value,
        perform action: @escaping (Value) -> Void
    ) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            onChange(of: value, perform: action)
        }
    }
}

/// Opaque cover shown over the window while App Lock is enabled and the scene is not active, so the
/// streamed desktop never lands in the iOS app-switcher snapshot.
private struct AppLockPrivacyCover: View {
    var body: some View {
        ZStack {
            ControlBackground()
            Image(systemName: "lock.fill")
                .font(.system(size: 40, weight: .ultraLight))
                .foregroundStyle(ControlDesign.accent)
        }
        .modifier(ControlPaperTheme())
    }
}

#if canImport(UIKit)
/// Puts App Lock in a window of its own. Sessions open in a full-screen cover and tools in
/// sheets, both of which draw above anything the root view overlays, so an overlay there left
/// an open Mac visible and usable while the app was locked, and in the app switcher.
@MainActor
private final class AppLockShield {
    private var windows: [ObjectIdentifier: UIWindow] = [:]
    private var observers: Set<AnyCancellable> = []

    func install(_ appLock: AppLockService) {
        guard observers.isEmpty else { return }
        // UIKit posts these on the main thread, before the app-switcher snapshot is taken.
        let center = NotificationCenter.default
        center.publisher(for: UIScene.willDeactivateNotification)
            .sink { [weak self] note in self?.update(note.object, appLock: appLock, locked: appLock.isLocked, active: false) }
            .store(in: &observers)
        center.publisher(for: UIScene.didEnterBackgroundNotification)
            .sink { _ in appLock.handleSceneBackground() }
            .store(in: &observers)
        center.publisher(for: UIScene.didActivateNotification)
            .sink { [weak self] note in
                // Decide on locking first, so the desktop never flashes before the lock does.
                appLock.handleSceneActive()
                self?.update(note.object, appLock: appLock, locked: appLock.isLocked, active: true)
            }
            .store(in: &observers)
        appLock.$isLocked
            .sink { [weak self] locked in
                BluetoothInputController.isSuspended = locked
                for scene in UIApplication.shared.connectedScenes {
                    self?.update(scene, appLock: appLock, locked: locked, active: scene.activationState == .foregroundActive)
                }
            }
            .store(in: &observers)
    }

    private func update(_ object: Any?, appLock: AppLockService, locked: Bool, active: Bool) {
        guard let scene = object as? UIWindowScene else { return }
        let id = ObjectIdentifier(scene)
        guard locked || (appLock.isEnabled && !active) else {
            guard let window = windows.removeValue(forKey: id) else { return }
            window.isHidden = true
            return
        }
        // Face ID itself deactivates the scene: leave the lock screen that asked for it alone.
        if locked, windows[id]?.rootViewController is UIHostingController<ControlLockView> { return }
        let window = windows[id] ?? UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        // A separate window does not inherit the appearance chosen in Settings.
        let appearance = UserDefaults.standard.string(forKey: ControlAppearance.storageKey).flatMap(ControlAppearance.init)
        window.overrideUserInterfaceStyle = UIUserInterfaceStyle(appearance?.colorScheme)
        window.rootViewController = locked
            ? UIHostingController(rootView: ControlLockView(lockService: appLock))
            : UIHostingController(rootView: AppLockPrivacyCover())
        window.isHidden = false
        // A focused field behind the shield would keep taking keystrokes.
        if locked { scene.windows.forEach { $0.endEditing(true) } }
        windows[id] = window
    }
}

private struct AgeGateShieldRootView: View {
    @ObservedObject var ageGate: DeclaredAgeRangeGateModel
    let appName: String
    let minimumAge: Int

    var body: some View {
        VampAgeGateBlockedView(
            appName: appName,
            minimumAge: minimumAge,
            isChecking: ageGate.isChecking,
            onRetry: { ageGate.requestRetry() }
        )
        .modifier(ControlPaperTheme())
    }
}

/// Hosts `VampAgeGateBlockedView` in a dedicated `UIWindow` above ALL `fullScreenCover`s,
/// sheets, and `AppLockShield` so a blocked age-range check can never be bypassed by an
/// already-presented session cover or modal sheet.
@MainActor
private final class AgeGateShield {
    private var windows: [ObjectIdentifier: UIWindow] = [:]
    private var observers: Set<AnyCancellable> = []

    func install(_ ageGate: DeclaredAgeRangeGateModel, appName: String) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        center.publisher(for: UIScene.didActivateNotification)
            .sink { [weak self] note in
                self?.update(note.object, ageGate: ageGate, appName: appName)
            }
            .store(in: &observers)
        ageGate.$evaluation
            .sink { [weak self] _ in
                for scene in UIApplication.shared.connectedScenes {
                    self?.update(scene, ageGate: ageGate, appName: appName)
                }
            }
            .store(in: &observers)
        for scene in UIApplication.shared.connectedScenes {
            update(scene, ageGate: ageGate, appName: appName)
        }
    }

    private func update(_ object: Any?, ageGate: DeclaredAgeRangeGateModel, appName: String) {
        guard let scene = object as? UIWindowScene else { return }
        let id = ObjectIdentifier(scene)
        guard case .blocked(let minimumAge) = ageGate.presentationState else {
            guard let window = windows.removeValue(forKey: id) else { return }
            window.isHidden = true
            return
        }
        if windows[id]?.rootViewController is UIHostingController<AgeGateShieldRootView> {
            windows[id]?.isHidden = false
            return
        }
        let window = windows[id] ?? UIWindow(windowScene: scene)
        window.windowLevel = .alert + 2
        let appearance = UserDefaults.standard.string(forKey: ControlAppearance.storageKey).flatMap(ControlAppearance.init)
        window.overrideUserInterfaceStyle = UIUserInterfaceStyle(appearance?.colorScheme)
        window.rootViewController = UIHostingController(
            rootView: AgeGateShieldRootView(
                ageGate: ageGate,
                appName: appName,
                minimumAge: minimumAge
            )
        )
        window.isHidden = false
        scene.windows.forEach { if $0 !== window { $0.endEditing(true) } }
        windows[id] = window
    }
}
#endif

@main
struct ClientiOSApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(ControlAppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var environment = ClientAppEnvironment.makeDefault(clientName: "Vamp Control", requestsDesktop: true)
    @StateObject private var keepaliveService = BackgroundKeepaliveService()
    @StateObject private var appLock = AppLockService()
    @StateObject private var ageGate = DeclaredAgeRangeGateModel()
    #if canImport(UIKit)
    @State private var lockShield = AppLockShield()
    @State private var ageGateShield = AgeGateShield()
    #endif
    @State private var observersInstalled = false
    @State private var launchIsVisible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init() {
        CrashSafeStartupDiagnostics.mark("app.init.begin")
        CrashSafeStartupDiagnostics.mark("app.init.end")
    }

    var body: some Scene {
        WindowGroup {
            // Deployment target is iOS 18, so the legacy ClientShellView/RemoteDesktopView
            // fallback (the `if #available(iOS 16.1, *)` else-branch) was statically dead and
            // was removed along with those files. RootTabView is the sole live UI path.
            RootTabView(environment: environment, appLock: appLock)
            #if os(iOS)
            .onOpenURL { url in
                ControlDeepLinkRouter.shared.handleURL(url)
            }
            #endif
            .overlay {
                if launchIsVisible && !appLock.isLocked {
                    ControlLaunchView {
                        withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.22)) {
                            launchIsVisible = false
                        }
                    }
                    .transition(.opacity)
                }
            }
            .overlay {
                // Backs `AppLockShield`, which asks for the unlock: at launch this covers Home for
                // the moment before the scene activates. Independent of isLocked so
                // handleSceneActive's 15s grace is preserved.
                if appLock.isLocked || (appLock.isEnabled && scenePhase != .active) {
                    AppLockPrivacyCover()
                }
            }
            .modifier(ControlPaperTheme())
            .animation(.easeInOut(duration: 0.2), value: appLock.isLocked)
            .vampDeclaredAgeRangeGate(
                model: ageGate,
                appName: "Vamp Control",
                isReady: !launchIsVisible && !appLock.isLocked && scenePhase == .active,
                showsInlineOverlay: false,
                onBlocked: {
                    keepaliveService.end()
                    await ActiveTransportRegistry.shared.disconnectAll(reason: "age-gate-blocked")
                    await environment.sessionCoordinator.endSession()
                }
            )
            #if canImport(UIKit)
            .onAppear {
                lockShield.install(appLock)
                ageGateShield.install(ageGate, appName: "Vamp Control")
            }
            #endif
            // SF Pro for reading; monospace only where it carries meaning (labels, codes, the shell screen).
            .task {
                #if SCREENSHOTS && canImport(UIKit)
                if let renderDir = UserDefaults.standard.string(forKey: "VampRenderStoreMedia"), !renderDir.isEmpty {
                    launchIsVisible = false
                    await ControlStoreMediaRenderer.renderAll(to: URL(fileURLWithPath: renderDir))
                    return
                }
                #endif
                CrashSafeStartupDiagnostics.mark("app.scene.task.started")
                if appLock.isLocked { launchIsVisible = false }
                if !observersInstalled {
                    observersInstalled = true
                    keepaliveService.installObservers()
                    keepaliveService.onWakeRequested = { [weak environment = environment, weak appLock = appLock, weak ageGate = ageGate] in
                        guard let environment, appLock?.isLocked != true, ageGate?.isGateActive != true else { return }
                        Task { @MainActor in
                            await environment.sessionCoordinator.reconnectLast()
                        }
                    }
                }
            }
            .onChange(of: appLock.isLocked) { _, locked in
                if !locked && !ageGate.isGateActive && scenePhase == .active {
                    Task { @MainActor in
                        await environment.sessionCoordinator.reconnectLast()
                    }
                }
            }
            .onChangeCompat(of: scenePhase) { phase in
                CrashSafeStartupDiagnostics.mark("app.scene.phase", details: "\(phase)")
                switch phase {
                case .background:
                    launchIsVisible = false
                    appLock.handleSceneBackground()
                    if environment.sessionCoordinator.lastEndpoint != nil {
                        // Checkpoint, don't fight suspension: flush the local
                        // journal baseline inside iOS's short background
                        // window. The remote session keeps running on the Mac
                        // regardless — the socket is a view, not the session.
                        environment.sessionCoordinator.checkpointForBackground()
                        keepaliveService.begin()
                    }
                case .inactive:
                    if environment.sessionCoordinator.lastEndpoint != nil {
                        keepaliveService.begin()
                    }
                case .active:
                    appLock.handleSceneActive()
                    keepaliveService.end()
                    guard !appLock.isLocked, !ageGate.isGateActive else { return }
                    Task { @MainActor in
                        await environment.sessionCoordinator.reconnectLast()
                    }
                @unknown default:
                    break
                }
            }
        }
    }

}
