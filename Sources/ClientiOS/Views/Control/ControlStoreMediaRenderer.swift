#if SCREENSHOTS && canImport(UIKit)
import Discovery
import Foundation
import ScreenSharingRFB
import SharedModels
import SwiftUI
import UIKit

/// Screenshot-build-only renderer that captures genuine iOS 27 SwiftUI Liquid Glass views
/// at exact iPhone 6.7"/6.9" logical dimensions (430×932 pt @3x = 1290×2796 px) on the
/// simulator. Never compiled into Debug, Release, TestFlight, or App Store builds.
@MainActor
enum ControlStoreMediaRenderer {
    private static let viewport = CGSize(width: 430, height: 932)

    static func renderAll(to outputDir: URL) async {
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let defaults = UserDefaults.standard
        // Back up & temporarily clear any real saved Sync hosts so no real user Mac ever appears.
        let savedHostsKey = "com.remotedesktop.savedHosts"
        let backupSavedHosts = defaults.object(forKey: savedHostsKey)
        let backupKeyboardTheme = defaults.object(forKey: ControlKeyboardTheme.storageKey)
        defaults.removeObject(forKey: savedHostsKey)
        defaults.set(ControlKeyboardTheme.vampStudio.rawValue, forKey: ControlKeyboardTheme.storageKey)
        defer {
            if let backupSavedHosts {
                defaults.set(backupSavedHosts, forKey: savedHostsKey)
            }
            if let backupKeyboardTheme {
                defaults.set(backupKeyboardTheme, forKey: ControlKeyboardTheme.storageKey)
            } else {
                defaults.removeObject(forKey: ControlKeyboardTheme.storageKey)
            }
            defaults.removeObject(forKey: "VampScreenshotDisableLiveDiscovery")
            defaults.removeObject(forKey: "VampScreenshotStandardSafeInsets")
            defaults.removeObject(forKey: "VampScreenshotShowsStats")
            defaults.removeObject(forKey: "VampScreenshotDeckMode")
            defaults.removeObject(forKey: "VampScreenshotSimulateDuoPose")
            defaults.removeObject(forKey: "VampScreenshotLatchedCommand")
            defaults.removeObject(forKey: "VampScreenshotTrackpadTouch")
        }

        defaults.set(true, forKey: "VampScreenshotDisableLiveDiscovery")
        defaults.set(true, forKey: "VampScreenshotStandardSafeInsets")
        defaults.set(true, forKey: "control.onboarding.completed")
        defaults.set(true, forKey: "control.promo.syncInstalled")
        defaults.set(true, forKey: "control.screensharing.tipSeen")

        // Isolated UserDefaults suite so real simulator Screen Sharing hosts are untouched.
        let suiteName = "com.mesutcy.vamp.storemedia.\(UUID().uuidString)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let library = ScreenSharingLibraryViewModel(defaults: isolatedDefaults, cloudStore: nil)
        let studioHost = library.saveHost(
            SavedScreenSharingHost(
                displayName: "Mac Studio",
                hostname: "100.64.0.12",
                port: 5900,
                username: "alex",
                authMode: .macAccount,
                remembersPassword: true,
                bonjourServiceName: nil,
                lastConnected: Date(),
                viewOnly: false
            ),
            password: nil
        )
        _ = library.saveHost(
            SavedScreenSharingHost(
                displayName: "MacBook Pro",
                hostname: "100.64.0.42",
                port: 5900,
                username: "alex",
                authMode: .macAccount,
                remembersPassword: true,
                bonjourServiceName: nil,
                lastConnected: Date().addingTimeInterval(-3600),
                viewOnly: false
            ),
            password: nil
        )

        let environment = ClientAppEnvironment.makeDefault(clientName: "Vamp Control", requestsDesktop: true)
        let appLock = AppLockService()
        let companion = BeetCodeRemoteSessionViewModel()
        let usage = DailyStreamingUsage()
        let unlock = StreamingUnlockStore()

        // 1. Home (Dark Liquid Glass)
        defaults.set(ControlAppearance.dark.rawValue, forKey: ControlAppearance.storageKey)
        // Throwaway warm-up: the first capture of a run has been missing the saved Mac cards.
        defaults.set(ControlAppearance.light.rawValue, forKey: ControlAppearance.storageKey)
        await capture(name: "00-warmup.png", to: outputDir, style: .light, settleSeconds: 2.5) {
            standardIPhoneTabScaffold(
                environment: environment,
                appLock: appLock,
                companion: companion,
                library: library,
                usage: usage,
                unlock: unlock,
                scheme: .light
            )
        }
        defaults.set(ControlAppearance.dark.rawValue, forKey: ControlAppearance.storageKey)

        for _ in 0..<2 {
            await capture(name: "01-home-dark.png", to: outputDir, style: .dark, settleSeconds: 2.5) {
                standardIPhoneTabScaffold(
                    environment: environment,
                    appLock: appLock,
                    companion: companion,
                    library: library,
                    usage: usage,
                    unlock: unlock,
                    scheme: .dark
                )
            }
        }

        // 2. Home (Light Liquid Glass)
        defaults.set(ControlAppearance.light.rawValue, forKey: ControlAppearance.storageKey)
        await capture(name: "02-home-light.png", to: outputDir, style: .light, settleSeconds: 0.9) {
            standardIPhoneTabScaffold(
                environment: environment,
                appLock: appLock,
                companion: companion,
                library: library,
                usage: usage,
                unlock: unlock,
                scheme: .light
            )
        }

        defaults.set(ControlAppearance.dark.rawValue, forKey: ControlAppearance.storageKey)

        // 3. Add a Mac — Vamp Sync tab (2-tile Vamp Sync / Screen Sharing switcher)
        defaults.set(false, forKey: "VampScreenshotExpandSteps")
        defaults.set(false, forKey: "VampScreenshotPrefillVNC")
        await capture(name: "03-add-mac-sync.png", to: outputDir, style: .dark, settleSeconds: 0.7) {
            ControlAddMacView(
                hosts: environment.sharedHostsViewModel,
                companion: companion,
                screenSharing: library,
                onConnectSync: { _ in },
                onConnectScreenSharing: { _, _ in },
                initialSource: .sync
            )
            .preferredColorScheme(.dark)
            .tint(ControlDesign.accent)
        }

        // 4. Add a Mac — Screen Sharing ("No Mac app needed") with 3-step Mac setup & copyable whoami chip
        defaults.set(true, forKey: "VampScreenshotExpandSteps")
        defaults.set(false, forKey: "VampScreenshotPrefillVNC")
        await capture(name: "04-add-mac-screen-sharing-steps.png", to: outputDir, style: .dark, settleSeconds: 0.8) {
            ControlAddMacView(
                hosts: environment.sharedHostsViewModel,
                companion: companion,
                screenSharing: library,
                onConnectSync: { _ in },
                onConnectScreenSharing: { _, _ in },
                initialSource: .screenSharing
            )
            .preferredColorScheme(.dark)
            .tint(ControlDesign.accent)
        }

        // 5. Add a Mac — Screen Sharing filled and ready to connect
        defaults.set(false, forKey: "VampScreenshotExpandSteps")
        defaults.set(true, forKey: "VampScreenshotPrefillVNC")
        await capture(name: "05-add-mac-screen-sharing-filled.png", to: outputDir, style: .dark, settleSeconds: 0.8) {
            ControlAddMacView(
                hosts: environment.sharedHostsViewModel,
                companion: companion,
                screenSharing: library,
                onConnectSync: { _ in },
                onConnectScreenSharing: { _, _ in },
                initialSource: .screenSharing
            )
            .preferredColorScheme(.dark)
            .tint(ControlDesign.accent)
        }

        defaults.set(false, forKey: "VampScreenshotExpandSteps")
        defaults.set(false, forKey: "VampScreenshotPrefillVNC")

        // 6. Setup & Screen Sharing Guide
        await capture(name: "06-guide-setup.png", to: outputDir, style: .dark, settleSeconds: 0.8) {
            ControlGuideView(initialTopic: .setup)
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
        }

        // 7. Troubleshooting & Fixes Guide
        await capture(name: "07-guide-fixes.png", to: outputDir, style: .dark, settleSeconds: 0.8) {
            ControlGuideView(initialTopic: .troubleshooting)
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
        }

        // 8-12. Live Screen Sharing Session captures (connected over local synthetic RFB server)
        let rfbPort = UInt16(defaults.integer(forKey: "VampScreenshotRFBPort"))
        if rfbPort > 0 {
            let liveHost = SavedScreenSharingHost(
                id: studioHost.id,
                displayName: "Studio Mac",
                hostname: "127.0.0.1",
                port: rfbPort,
                username: "",
                authMode: .none,
                remembersPassword: false,
                viewOnly: false
            )

            // 8. Live session — Fit screen + stats pill + shortcuts strip open
            defaults.set("direct", forKey: "client.screensharing.inputMode")
            defaults.set(true, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(false, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.0, forKey: "VampScreenshotViewportZoom")
            defaults.set(false, forKey: "VampScreenshotFillScreen")
            defaults.set("", forKey: "VampScreenshotToast")
            await capture(name: "08-session-shortcuts.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 9. Live session — 1.45x crisp workspace zoom + shortcuts strip open (hero screenshot!)
            defaults.set(true, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(false, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.45, forKey: "VampScreenshotViewportZoom")
            defaults.set(false, forKey: "VampScreenshotFillScreen")
            defaults.set("", forKey: "VampScreenshotToast")
            await capture(name: "09-session-shortcuts-zoomed.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 10. Clean base session (dock + stats pill, no shortcuts)
            defaults.set(false, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(false, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.0, forKey: "VampScreenshotViewportZoom")
            defaults.set("", forKey: "VampScreenshotToast")
            await capture(name: "10-session-clean.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 11. Zoom & Pan active pill (1.8x)
            defaults.set(false, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(true, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.8, forKey: "VampScreenshotViewportZoom")
            defaults.set("", forKey: "VampScreenshotToast")
            await capture(name: "11-session-zoom-pill.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 12. Trackpad mode toast
            defaults.set("trackpad", forKey: "client.screensharing.inputMode")
            defaults.set(false, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(false, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.0, forKey: "VampScreenshotViewportZoom")
            defaults.set("Trackpad mode", forKey: "VampScreenshotToast")
            await capture(name: "12-session-trackpad.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 13. New Mac Hardware Keyboard deck (portrait split: Spotlight Mac desktop on top + 5-row Mac keys below, ⌘ latched crimson)
            let spotlightPort = UInt16(defaults.integer(forKey: "VampScreenshotRFBSpotlightPort"))
            let keyboardPort = spotlightPort > 0 ? spotlightPort : rfbPort
            defaults.set("direct", forKey: "client.screensharing.inputMode")
            defaults.set(false, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(false, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.0, forKey: "VampScreenshotViewportZoom")
            defaults.set(true, forKey: "VampScreenshotFillScreen")
            defaults.set("", forKey: "VampScreenshotToast")
            defaults.set("keyboard", forKey: "VampScreenshotDeckMode")
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(true, forKey: "VampScreenshotLatchedCommand")
            defaults.set(false, forKey: "VampScreenshotTrackpadTouch")
            await capture(name: "13-session-mac-keyboard.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: keyboardPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 14. New Unified Trackpad Deck (portrait split: Mac desktop on top + trackpad well below with crimson contact glow)
            defaults.set("trackpad", forKey: "client.screensharing.inputMode")
            defaults.set(true, forKey: "VampScreenshotFillScreen")
            defaults.set("trackpad", forKey: "VampScreenshotDeckMode")
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(false, forKey: "VampScreenshotLatchedCommand")
            defaults.set(true, forKey: "VampScreenshotTrackpadTouch")
            await capture(name: "14-session-trackpad-deck.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 15. iPhone Duo Laptop Pose (turned horizontally: upper half Mac desktop, lower half full Trackpad)
            let duoPortraitSize = CGSize(width: 669, height: 951)
            defaults.set(false, forKey: "VampScreenshotStandardSafeInsets")
            defaults.set(false, forKey: "VampScreenshotFillScreen")
            defaults.set("trackpad", forKey: "VampScreenshotDeckMode")
            defaults.set("laptop", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(false, forKey: "VampScreenshotLatchedCommand")
            defaults.set(true, forKey: "VampScreenshotTrackpadTouch")
            await capture(
                name: "15-duo-laptop-trackpad.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 1.5,
                fullBleed: true,
                customSize: duoPortraitSize,
                horizontalSizeClass: .regular
            ) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 16. iPhone Duo Laptop Pose (turned horizontally: upper half Mac desktop, lower half 5-row Mac Keyboard)
            defaults.set("keyboard", forKey: "VampScreenshotDeckMode")
            defaults.set("laptop", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(true, forKey: "VampScreenshotLatchedCommand")
            defaults.set(false, forKey: "VampScreenshotTrackpadTouch")
            await capture(
                name: "16-duo-laptop-keyboard.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 1.5,
                fullBleed: true,
                customSize: duoPortraitSize,
                horizontalSizeClass: .regular
            ) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: keyboardPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // App Store Duo slides: a folded cover (466 x 678 pt, 1398 x 2034 px) and the unfolded
            // display (951 x 669 pt, 2853 x 2007 px).
            let duoCoverSize = CGSize(width: 466, height: 678)
            let duoUnfoldedSize = CGSize(width: 951, height: 669)

            // 21. Folded cover: the Mac list on the cover screen.
            defaults.set(ControlAppearance.dark.rawValue, forKey: ControlAppearance.storageKey)
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            await capture(
                name: "21-duo-folded-focused.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 2.5,
                customSize: duoCoverSize
            ) {
                ControlHomeView(
                    environment: environment,
                    appLock: appLock,
                    companion: companion,
                    screenSharing: library,
                    usage: usage,
                    unlock: unlock
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 22. Folded cover: Add a Mac.
            defaults.set(false, forKey: "VampScreenshotExpandSteps")
            defaults.set(false, forKey: "VampScreenshotPrefillVNC")
            await capture(
                name: "22-duo-add-a-mac.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 0.8,
                customSize: duoCoverSize
            ) {
                ControlAddMacView(
                    hosts: environment.sharedHostsViewModel,
                    companion: companion,
                    screenSharing: library,
                    onConnectSync: { _ in },
                    onConnectScreenSharing: { _, _ in },
                    initialSource: .screenSharing
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 23. Unfolded: the library and the stage on two pages. The vertical rail stays off: it sat over the stage.
            await capture(
                name: "23-duo-two-pages.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 2.5,
                customSize: duoUnfoldedSize,
                horizontalSizeClass: .regular,
                showsDuoVerticalBar: false
            ) {
                if #available(iOS 18.0, *) {
                    duoTabScaffold(
                        environment: environment,
                        appLock: appLock,
                        companion: companion,
                        library: library,
                        usage: usage,
                        unlock: unlock,
                        scheme: .dark
                    )
                } else {
                    EmptyView()
                }
            }

            // 24. Unfolded: the Mac fills the open display.
            defaults.set(false, forKey: "VampScreenshotStandardSafeInsets")
            defaults.set(true, forKey: "VampScreenshotFillScreen")
            defaults.set(false, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set("direct", forKey: "client.screensharing.inputMode")
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            await capture(
                name: "24-duo-unfold.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 1.5,
                fullBleed: true,
                customSize: duoUnfoldedSize,
                horizontalSizeClass: .regular
            ) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 25. Half-open, book pose: the Mac on one panel, the trackpad on the other.
            defaults.set(false, forKey: "VampScreenshotFillScreen")
            defaults.set("trackpad", forKey: "VampScreenshotDeckMode")
            defaults.set("book", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(false, forKey: "VampScreenshotLatchedCommand")
            defaults.set(true, forKey: "VampScreenshotTrackpadTouch")
            await capture(
                name: "25-duo-fold-halfway.png",
                to: outputDir,
                style: .dark,
                settleSeconds: 1.5,
                fullBleed: true,
                customSize: duoUnfoldedSize,
                horizontalSizeClass: .regular
            ) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: rfbPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")

            // 26. Unfolded, light: the two-page home in the light Liquid Glass theme.
            defaults.set(ControlAppearance.light.rawValue, forKey: ControlAppearance.storageKey)
            await capture(
                name: "26-duo-light-dark-glass.png",
                to: outputDir,
                style: .light,
                settleSeconds: 2.5,
                customSize: duoUnfoldedSize,
                horizontalSizeClass: .regular,
                showsDuoVerticalBar: false
            ) {
                if #available(iOS 18.0, *) {
                    duoTabScaffold(
                        environment: environment,
                        appLock: appLock,
                        companion: companion,
                        library: library,
                        usage: usage,
                        unlock: unlock,
                        scheme: .light
                    )
                } else {
                    EmptyView()
                }
            }
            defaults.set(ControlAppearance.dark.rawValue, forKey: ControlAppearance.storageKey)

            // 17. Theme QA — Liquid Glass keyboard deck
            defaults.set(true, forKey: "VampScreenshotStandardSafeInsets")
            defaults.set(true, forKey: "VampScreenshotFillScreen")
            defaults.set("keyboard", forKey: "VampScreenshotDeckMode")
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(true, forKey: "VampScreenshotLatchedCommand")
            defaults.set(false, forKey: "VampScreenshotTrackpadTouch")
            defaults.set(ControlKeyboardTheme.liquidGlass.rawValue, forKey: ControlKeyboardTheme.storageKey)
            await capture(name: "17-session-keyboard-liquid-glass.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: keyboardPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 18. Theme QA — Space Black MacBook + Touch Bar keyboard deck
            defaults.set(ControlKeyboardTheme.spaceBlack.rawValue, forKey: ControlKeyboardTheme.storageKey)
            await capture(name: "18-session-keyboard-space-black.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: keyboardPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 19. Settings QA — Keyboard Theme picker in Appearance section
            defaults.set(ControlKeyboardTheme.vampStudio.rawValue, forKey: ControlKeyboardTheme.storageKey)
            await capture(name: "19-settings-keyboard-theme.png", to: outputDir, style: .dark, settleSeconds: 0.8) {
                ControlSettingsView(
                    environment: environment,
                    appLock: appLock,
                    companion: companion,
                    screenSharing: library,
                    unlock: unlock,
                    usage: usage
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            // 20. Native iOS Keyboard bridge QA — verify compact bar sits cleanly at bottom (never expands full screen)
            defaults.set(true, forKey: "VampScreenshotStandardSafeInsets")
            defaults.set(false, forKey: "VampScreenshotFillScreen")
            defaults.set("systemKeyboard", forKey: "VampScreenshotDeckMode")
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(false, forKey: "VampScreenshotLatchedCommand")
            defaults.set(false, forKey: "VampScreenshotTrackpadTouch")
            defaults.set(ControlKeyboardTheme.vampStudio.rawValue, forKey: ControlKeyboardTheme.storageKey)
            await capture(name: "20-session-ios-keyboard.png", to: outputDir, style: .dark, settleSeconds: 1.5, fullBleed: true) {
                ScreenSharingSessionView(
                    host: liveHost,
                    connectHostname: "127.0.0.1",
                    connectPort: keyboardPort,
                    credentials: RFBCredentials(authMode: .none),
                    appLock: appLock,
                    onUpdateCredentials: { _, _ in },
                    onConnected: { _ in },
                    onThumbnail: { _ in },
                    onClose: {}
                )
                .preferredColorScheme(.dark)
                .tint(ControlDesign.accent)
            }

            defaults.set(true, forKey: "VampScreenshotStandardSafeInsets")
            defaults.set("direct", forKey: "client.screensharing.inputMode")
            defaults.set(false, forKey: "VampScreenshotShowsShortcuts")
            defaults.set(false, forKey: "VampScreenshotShowsStats")
            defaults.set(false, forKey: "VampScreenshotAdjustsViewport")
            defaults.set(1.0, forKey: "VampScreenshotViewportZoom")
            defaults.set(false, forKey: "VampScreenshotFillScreen")
            defaults.set("", forKey: "VampScreenshotToast")
            defaults.set("", forKey: "VampScreenshotDeckMode")
            defaults.set("", forKey: "VampScreenshotSimulateDuoPose")
            defaults.set(false, forKey: "VampScreenshotLatchedCommand")
            defaults.set(false, forKey: "VampScreenshotTrackpadTouch")
        }

        try? "DONE\n".write(to: outputDir.appendingPathComponent(".done"), atomically: true, encoding: .utf8)
    }

    @ViewBuilder
    private static func standardIPhoneTabScaffold(
        environment: ClientAppEnvironment,
        appLock: AppLockService,
        companion: BeetCodeRemoteSessionViewModel,
        library: ScreenSharingLibraryViewModel,
        usage: DailyStreamingUsage,
        unlock: StreamingUnlockStore,
        scheme: ColorScheme
    ) -> some View {
        ZStack(alignment: .bottom) {
            ControlHomeView(
                environment: environment,
                appLock: appLock,
                companion: companion,
                screenSharing: library,
                usage: usage,
                unlock: unlock
            )
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: 68)
            }

            // Standard iPhone Liquid Glass floating tab bar (avoids iPhone Duo side-rail shift
            // when generating APP_IPHONE_67 captures on the Duo simulator).
            HStack(spacing: 4) {
                tabPillItem(title: "Macs", symbol: "display", selected: true, scheme: scheme)
                tabPillItem(title: "Trusted", symbol: "checkmark.shield", selected: false, scheme: scheme)
                tabPillItem(title: "Settings", symbol: "gearshape", selected: false, scheme: scheme)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .controlGlass(radius: 30, emphasis: .elevated)
            .padding(.horizontal, 52)
            .padding(.bottom, 10)
        }
        .tint(ControlDesign.accent)
        .preferredColorScheme(scheme)
        .environmentObject(PaletteManager.shared)
    }

    /// The Macs page of the Duo home at the unfolded size. The tab bar is left out of the capture:
    /// iOS 27 draws it over the stage, so the store frame shows the page alone.
    @available(iOS 18.0, *)
    private static func duoTabScaffold(
        environment: ClientAppEnvironment,
        appLock: AppLockService,
        companion: BeetCodeRemoteSessionViewModel,
        library: ScreenSharingLibraryViewModel,
        usage: DailyStreamingUsage,
        unlock: StreamingUnlockStore,
        scheme: ColorScheme
    ) -> some View {
        ControlHomeView(
            environment: environment,
            appLock: appLock,
            companion: companion,
            screenSharing: library,
            usage: usage,
            unlock: unlock
        )
        .tint(ControlDesign.accent)
        .preferredColorScheme(scheme)
        .environmentObject(PaletteManager.shared)
    }

    private static func tabPillItem(title: String, symbol: String, selected: Bool, scheme: ColorScheme) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: selected ? .semibold : .regular))
            Text(title)
                .font(.system(size: 10, weight: selected ? .semibold : .medium))
        }
        .foregroundStyle(selected ? ControlDesign.accent : ControlDesign.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(
            selected ? (scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)) : Color.clear,
            in: Capsule()
        )
    }

    private static func capture<V: View>(
        name: String,
        to dir: URL,
        style: UIUserInterfaceStyle,
        settleSeconds: Double,
        fullBleed: Bool = false,
        customSize: CGSize? = nil,
        horizontalSizeClass: UIUserInterfaceSizeClass = .compact,
        showsDuoVerticalBar: Bool = false,
        @ViewBuilder content: () -> V
    ) async {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }

        let targetSize = customSize ?? viewport
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: targetSize)
        window.overrideUserInterfaceStyle = style
        window.backgroundColor = style == .dark ? .black : .white
        window.windowLevel = .alert + 10

        let wrapped = Group {
            if fullBleed {
                content()
            } else {
                content()
                    .safeAreaPadding(EdgeInsets(top: 59, leading: 0, bottom: 34, trailing: 0))
            }
        }
        .modifier(DisableDuoVerticalBarModifier(enabled: !showsDuoVerticalBar))

        let host = NoVerticalBarHostingController(rootView: wrapped)
        host.disablesVerticalBar = !showsDuoVerticalBar
        host.safeAreaRegions = []
        host.overrideUserInterfaceStyle = style
        host.view.frame = CGRect(origin: .zero, size: targetSize)
        host.view.backgroundColor = style == .dark ? .black : .white

        let container = NoVerticalBarContainerController()
        container.disablesVerticalBar = !showsDuoVerticalBar
        container.overrideUserInterfaceStyle = style
        container.view.frame = CGRect(origin: .zero, size: targetSize)
        container.addChild(host)
        container.view.addSubview(host.view)
        host.view.frame = CGRect(origin: .zero, size: targetSize)
        host.didMove(toParent: container)

        host.traitOverrides.horizontalSizeClass = horizontalSizeClass
        host.traitOverrides.verticalSizeClass = .regular
        host.traitOverrides.displayScale = 3.0
        host.traitOverrides.userInterfaceStyle = style

        window.rootViewController = container
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        try? await Task.sleep(for: .seconds(settleSeconds))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 3.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: CGRect(origin: .zero, size: targetSize), afterScreenUpdates: true)
        }
        if let data = image.pngData() {
            try? data.write(to: dir.appendingPathComponent(name))
        }

        window.isHidden = true
        window.rootViewController = nil
    }
}

struct DisableDuoVerticalBarModifier: ViewModifier {
    var enabled = true

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if enabled, #available(iOS 27.1, *) {
            content.toolbarVerticalBehavior(.disabled)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private final class NoVerticalBarContainerController: UIViewController {
    var disablesVerticalBar = true

    #if compiler(>=6.4)
    @available(iOS 27.1, *)
    override var preferredVerticalBarBehavior: UIVerticalBarBehavior {
        disablesVerticalBar ? .disabled : super.preferredVerticalBarBehavior
    }
    #endif
}

private final class NoVerticalBarHostingController<Content: View>: UIHostingController<Content> {
    var disablesVerticalBar = true

    #if compiler(>=6.4)
    @available(iOS 27.1, *)
    override var preferredVerticalBarBehavior: UIVerticalBarBehavior {
        disablesVerticalBar ? .disabled : super.preferredVerticalBarBehavior
    }
    #endif
}
#endif
