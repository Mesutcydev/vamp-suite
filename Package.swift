// swift-tools-version: 5.9

import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

func packagePathExists(_ relativePath: String) -> Bool {
    FileManager.default.fileExists(
        atPath: packageRoot.appendingPathComponent(relativePath).path
    )
}

// These legacy, ignored files can exist in pre-open-source working copies. Keep
// SwiftPM quiet locally without producing invalid-exclude warnings in clean clones.
let hostAppLocalExcludes = packagePathExists("Sources/HostApp/Assets.xcassets")
    ? ["Assets.xcassets"]
    : []
let clientLocalExcludes = packagePathExists("Sources/ClientiOS/StreamingPaywallView.swift")
    ? ["StreamingPaywallView.swift"]
    : []

let package = Package(
    name: "VampSuiteCore",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v13),
        // The shared packages are linked by iOS 18 targets (Vamp Stream, Vamp Terminal)
        // and the iOS 17 Vamp Control app, so the package floor stays at .v16.
        // Each Xcode target sets its own IPHONEOS_DEPLOYMENT_TARGET.
        .iOS(.v16),
        .visionOS(.v1)
    ],
    products: [
        .library(name: "SharedModels", targets: ["SharedModels"]),
        .library(name: "SharedProtocol", targets: ["SharedProtocol"]),
        .library(name: "SharedUtilities", targets: ["SharedUtilities"]),
        .library(name: "CaptureEngine", targets: ["CaptureEngine"]),
        .library(name: "EncodeEngine", targets: ["EncodeEngine"]),
        .library(name: "TransportWebRTC", targets: ["TransportWebRTC"]),
        .library(name: "InputControl", targets: ["InputControl"]),
        .library(name: "Permissions", targets: ["Permissions"]),
        .library(name: "Discovery", targets: ["Discovery"]),
        .library(name: "Diagnostics", targets: ["Diagnostics"]),
        .library(name: "HostWidgetShared", targets: ["HostWidgetShared"]),
        .library(name: "SharedUI", targets: ["SharedUI"]),
        .library(name: "ScreenSharingRFB", targets: ["ScreenSharingRFB"])
    ],
    dependencies: [
        // Pinned below 1.19.0: that release added a build-tool plugin whose host executable
        // (SwiftTermBuildInfoGenerator) Xcode cannot place for an iOS destination, breaking
        // every iOS build. 1.18.0 is the last release without it.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.18.0")
    ],
    targets: [
        .target(
            name: "SharedModels",
            swiftSettings: [
                // Leaf target: begin the strict-concurrency rollout here so the
                // compiler verifies Sendable correctness for the shared session
                // models instead of relying on manual isolation alone.
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        // Vendored opus 1.6.1 (Xiph) C codec, float build. SIMD/fixed-point/test/demo
        // sources are excluded; the kept sources are pure portable C. Hung off
        // SharedProtocol (below) because both the host encode path and the client decode
        // path already import SharedProtocol and every app links it — so the codec links
        // transitively into all three apps with no Xcode-project changes.
        .target(
            name: "Copus",
            exclude: ["celt/arm", "celt/x86", "silk/arm", "silk/x86"],
            publicHeadersPath: "include",
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .define("OPUS_WILL_BE_SLOW"),
                .headerSearchPath("."),
                .headerSearchPath("celt"),
                .headerSearchPath("silk"),
                .headerSearchPath("silk/float")
            ]
        ),
        .target(
            name: "SharedProtocol",
            dependencies: ["SharedModels", "Copus"],
            swiftSettings: [
                .enableUpcomingFeature("StrictConcurrency")
            ]
        ),
        // Tiny ObjC helpers (NSException catch / AVAudioPlayerNode start). Kept as its
        // own target because SwiftPM rejects mixed-language sources in one target.
        .target(
            name: "RDObjCSupport",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("AVFAudio"),
                .linkedFramework("Foundation")
            ]
        ),
        .target(
            name: "SharedUtilities",
            dependencies: ["SharedModels", "RDObjCSupport"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(name: "CaptureEngine", dependencies: ["SharedModels"]),
        .target(
            name: "EncodeEngine",
            dependencies: ["SharedModels"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(name: "TransportWebRTC", dependencies: ["SharedModels", "SharedProtocol", "SharedUtilities"]),
        .target(
            name: "InputControl",
            dependencies: ["SharedModels"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(
            name: "Permissions",
            dependencies: ["SharedModels"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(name: "Discovery", dependencies: ["SharedModels", "SharedProtocol", "SharedUtilities", "TransportWebRTC", "Permissions"]),
        .target(
            name: "Diagnostics",
            dependencies: ["SharedModels"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(
            name: "HostWidgetShared",
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(
            name: "SharedUI",
            dependencies: ["SharedModels"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]
        ),
        .target(
            name: "ScreenSharingRFB",
            dependencies: ["SharedModels", "SharedUtilities"],
            swiftSettings: [.enableUpcomingFeature("StrictConcurrency")],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .executableTarget(
            name: "HostApp",
            dependencies: [
                "SharedModels",
                "SharedProtocol",
                "SharedUtilities",
                "CaptureEngine",
                "EncodeEngine",
                "TransportWebRTC",
                "InputControl",
                "Permissions",
                "Discovery",
                "Diagnostics",
                "HostWidgetShared",
                "SharedUI"
            ],
            exclude: hostAppLocalExcludes,
            resources: [
                .process("Localizable.xcstrings"),
                .process("PrivacyInfo.xcprivacy"),
                .copy("Resources/BrowserControl")
            ]
        ),
        .target(
            name: "ClientiOS",
            dependencies: [
                "SharedModels",
                "SharedProtocol",
                "SharedUtilities",
                "TransportWebRTC",
                "Discovery",
                "Diagnostics",
                "Permissions",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            path: "Sources/ClientiOS",
            exclude: [
                "AppStreamBrowserView.swift",
                "AnnotationOverlayStore.swift",
                "AppIntents.swift",
                "AppLockService.swift",
                "Assets.xcassets",
                "BackgroundKeepaliveService.swift",
                "BluetoothInputController.swift",
                "BluetoothInputStatusView.swift",
                "ClientiOSApp.swift",
                "Components",
                "DesignSystem",
                "KeyboardOverlayView.swift",
                "LiveActivityService.swift",
                "LocalCursorOverlay.swift",
                "PrivacyInfo.xcprivacy",
                "ReceivedFileSaveSheet.swift",
                "RemoteInteractionViewModel.swift",
                "ScreenAIToolsView.swift",
                "SessionNotesStore.swift",
                "TerminalModeView.swift",
                "VampTerminalGuideView.swift",
                "VampTerminalHomeView.swift",
                "VampTerminalPaneView.swift",
                "VampTerminalWorkspaceView.swift",
                "Views",
                "VoiceDictationService.swift"
            ] + clientLocalExcludes,
            sources: [
                "AgentControlRoomModel.swift",
                "AppHaptics.swift",
                "BeetCodeRemoteClient.swift",
                "AppStreamViewModel.swift",
                "BonjourWakeService.swift",
                "ClientAppEnvironment.swift",
                "ClientAudioRenderer.swift",
                "ClientFileTransferPreference.swift",
                "ClientClipboardSyncManager.swift",
                "ClientFileTransferManager.swift",
                "ClientDiagnostics.swift",
                "ClientHostBlockedState.swift",
                "ClientReconnectCoordinator.swift",
                "ClientSessionCoordinator.swift",
                "ClientSettingsSyncService.swift",
                "ClientTerminalSessionManager.swift",
                "TerminalWorkspaceViewModel.swift",
                "ClientTrustedHostsViewModel.swift",
                "CrashSafeStartupDiagnostics.swift",
                "DisplayLayoutViewModel.swift",
                "HostsListViewModel.swift",
                "MacUnlockCredentialStore.swift",
                "Models/Display.swift",
                "Models/Host.swift",
                "Models/Session.swift",
                "RemoteDisplayViewModel.swift",
                "RemoteSessionControlling.swift",
                "SessionScreenshotService.swift",
                "SessionStatsViewModel.swift",
                "VideoFrameDecoderView.swift",
                "WakeCoordinator.swift",
                "WakeOnLANService.swift"
            ],
            resources: [
                .process("Localizable.xcstrings")
            ]
        ),
        .testTarget(
            name: "VampSuiteCoreTests",
            dependencies: [
                "SharedModels",
                "SharedProtocol",
                "SharedUtilities",
                "CaptureEngine",
                "Discovery",
                "Diagnostics",
                "EncodeEngine",
                "TransportWebRTC",
                "InputControl",
                "Permissions",
                "HostApp",
                "ClientiOS",
                "ScreenSharingRFB",
                "SharedUI"
            ],
            path: "Tests/RemoteDesktopToolTests"
        )
    ]
)
