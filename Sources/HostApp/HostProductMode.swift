import EncodeEngine
import Foundation
import SharedModels

/// Product surface exposed by a host build.
///
/// The full Vamp Host keeps the original remote-desktop capabilities. Vamp
/// Terminal Host uses the same signed signaling and authenticated data-channel
/// stack, but advertises and accepts terminal clients only. Keeping this as a
/// host-side policy makes the two macOS apps share the security fixes without
/// making the light app grow a screen-control surface.
enum HostProductMode: String, CaseIterable, Sendable {
    case full
    case terminalOnly
    /// A pairing-first menu-bar host with the full authenticated streaming stack,
    /// its own product identity, and a compact settings surface.
    case mini

    var isTerminalOnly: Bool {
        self == .terminalOnly
    }

    /// Sync's compatibility default is app-window capture. New Mac Control
    /// clients opt into desktop capture via `startsWithAppBrowser(for:)`.
    var isAppStreamingOnly: Bool {
        self == .mini
    }

    /// A client explicitly opts into desktop capture via `.supportsDesktopControl`.
    /// Preserve the app-first handshake for clients without `.supportsDesktopControl`.
    /// Audio and terminal capabilities are gated by runtime policy / settings so
    /// Sync never advertises capabilities that are disabled on this Mac.
    func sessionCapabilities(
        for client: HostCapabilityFlags,
        audioEnabled: Bool = false,
        terminalEnabled: Bool = false
    ) -> HostCapabilityFlags {
        var flags = advertisedCapabilities
        if self == .mini {
            if client.contains(.supportsDesktopControl) {
                flags.insert(.supportsMultiDisplay)
                if client.contains(.supportsMacClient) {
                    flags.insert(.supportsMacClient)
                }
            }
            if audioEnabled {
                flags.insert(.supportsAudioLater)
            }
            if terminalEnabled {
                flags.formUnion([
                    .supportsTerminal,
                    .supportsMultipleTerminals,
                    .supportsTerminalChat,
                    .supportsTaskPlans,
                    .supportsWorkspaces
                ])
            }
        }
        return flags
    }

    func startsWithAppBrowser(for client: HostCapabilityFlags) -> Bool {
        isAppStreamingOnly && !sessionCapabilities(for: client).contains(.supportsMultiDisplay)
    }

    var productTitle: String {
        switch self {
        case .full:
            return "Vamp Host"
        case .terminalOnly:
            return "Vamp Terminal Host"
        case .mini:
            return "\(VampProductIdentity.syncName)"
        }
    }

    var productSubtitle: String {
        switch self {
        case .full:
            return "Remote desktop and terminal access for your Mac."
        case .terminalOnly:
            return "A focused Mac host for Vamp Terminal."
        case .mini:
            return "A compact menu-bar sync host for \(VampProductIdentity.streamName)."
        }
    }

    /// H.264 remains in the terminal-only advertisement because the current
    /// WebRTC session contract still negotiates a media-capable peer connection
    /// even when no screen track is started. The light host never advertises
    /// screen, audio, input, or multi-display capabilities.
    var advertisedCapabilities: HostCapabilityFlags {
        switch self {
        case .full:
            var flags: HostCapabilityFlags = [
                .supportsH264,
                .supportsMultiDisplay,
                .supportsAudioLater,
                .supportsMacClient,
                .supportsCursorlessCapture,
                .supportsVideoFragmentation,
                .supportsCursorShape,
                .supportsBinaryFraming,
                .supportsControlAuthV2,
                .supportsQUICTransport,
                .supportsTerminal,
                .supportsMultipleTerminals,
                .supportsTerminalChat,
                .supportsTaskPlans,
                .supportsWorkspaces
            ]
            if VideoEncoderCapabilities.supportsHardwareHEVCEncode {
                flags.insert(.supportsHEVC)
                if #available(macOS 15.0, *), VideoEncoderCapabilities.supportsHardwareHEVCMain10Encode {
                    flags.insert(.supportsHDR10)
                }
                if VideoEncoderCapabilities.supportsHardwareHEVC444Encode {
                    flags.insert(.supportsTextSharpness)
                }
            }
            if VideoEncoderCapabilities.supportsHardwareAV1Encode {
                flags.insert(.supportsAV1)
            }
            #if !VAMP_APP_STORE
            if ClamshellVirtualDisplayService.isSupportedNonIsolated {
                flags.insert(.supportsVirtualDisplayProfiles)
            }
            #endif
            // App Streaming (window capture) needs ScreenCaptureKit APIs added in macOS 14.
            // Older hosts simply never advertise it, so clients keep plain Remote Control.
            if #available(macOS 14, *) { flags.insert(.supportsAppStreaming) }
            return flags
        case .mini:
            var flags: HostCapabilityFlags = [
                .supportsH264,
                .supportsVideoFragmentation,
                .supportsCursorlessCapture,
                .supportsCursorShape,
                .supportsBinaryFraming,
                .supportsQUICTransport,
                // QUIC is wired and negotiated only when the client advertises it; older
                // clients continue on the v1 TCP descriptor path.
                // Always advertise desktop viewing so MacHostsScreen doesn't falsely
                // label App Store (View Only) Sync as "Apps · Update Sync". Input and
                // remote control remain strictly gated by MacHostRuntimePolicy.
                .supportsDesktopControl,
                .supportsControlAuthV2
            ]
            if VideoEncoderCapabilities.supportsHardwareHEVCEncode {
                flags.insert(.supportsHEVC)
                if #available(macOS 15.0, *), VideoEncoderCapabilities.supportsHardwareHEVCMain10Encode {
                    flags.insert(.supportsHDR10)
                }
                if VideoEncoderCapabilities.supportsHardwareHEVC444Encode {
                    flags.insert(.supportsTextSharpness)
                }
            }
            if VideoEncoderCapabilities.supportsHardwareAV1Encode {
                flags.insert(.supportsAV1)
            }
            #if !VAMP_APP_STORE
            if ClamshellVirtualDisplayService.isSupportedNonIsolated {
                flags.insert(.supportsVirtualDisplayProfiles)
            }
            #endif
            if #available(macOS 14, *) { flags.insert(.supportsAppStreaming) }
            return flags
        case .terminalOnly:
            return [
                .supportsH264, .supportsTerminal, .supportsMultipleTerminals,
                .supportsTerminalChat, .supportsTaskPlans, .supportsWorkspaces
            ]
        }
    }

    var supportedCodecs: [String] {
        switch self {
        case .terminalOnly:
            return ["h264"]
        case .full, .mini:
            var codecs: [String] = []
            if VideoEncoderCapabilities.supportsHardwareAV1Encode {
                codecs.append("av1")
            }
            if VideoEncoderCapabilities.supportsHardwareHEVCEncode {
                codecs.append("hevc")
            }
            codecs.append("h264")
            return codecs
        }
    }
}
