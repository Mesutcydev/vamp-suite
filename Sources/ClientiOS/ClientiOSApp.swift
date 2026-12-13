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
            ControlDesign.canvas.ignoresSafeArea()
            Image(systemName: "lock.fill")
                .font(.system(size: 40, weight: .ultraLight))
                .foregroundStyle(ControlDesign.accent)
        }
    }
}

@main
struct ClientiOSApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(ControlAppDelegate.self) private var appDelegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var environment = ClientAppEnvironment.makeDefault(clientName: "Vamp Control", requestsDesktop: true)
    @StateObject private var keepaliveService = BackgroundKeepaliveService()
    @StateObject private var appLock = AppLockService()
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
                if appLock.isLocked {
                    ControlLockView(lockService: appLock)
                        .transition(.opacity)
                } else if appLock.isEnabled && scenePhase != .active {
                    // Privacy cover so the streamed desktop isn't captured into the iOS
                    // app-switcher snapshot (taken on .inactive) while App Lock is enabled.
                    // Independent of isLocked so handleSceneActive's 15s grace is preserved.
                    // No transition/animation: it must be on screen synchronously before the
                    // snapshot, or an unobscured frame could still be captured mid-fade.
                    AppLockPrivacyCover()
                }
            }
            .animation(.easeInOut(duration: 0.2), value: appLock.isLocked)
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
                    keepaliveService.onWakeRequested = { [weak environment = environment, weak appLock = appLock] in
                        guard let environment, appLock?.isLocked != true else { return }
                        Task { @MainActor in
                            await environment.sessionCoordinator.reconnectLast()
                        }
                    }
                }
            }
            .onChange(of: appLock.isLocked) { _, locked in
                if !locked && scenePhase == .active {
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
                    guard !appLock.isLocked else { return }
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
