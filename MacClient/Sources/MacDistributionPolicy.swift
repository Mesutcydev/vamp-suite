import Discovery
import Foundation
import SharedModels

/// App Store edition policy for Vamp Control on macOS. Delegates tailnet
/// classification and Guideline 4.2.7(a) app-window streaming validation to the
/// unified `VampDistributionPolicy` (including real DNS `getaddrinfo` resolution
/// and IPv4-mapped IPv6 `::ffff:` unwrapping).
enum MacDistributionPolicy {
    static let isAppStoreEdition: Bool = {
        #if VAMP_APP_STORE
        return true
        #else
        return false
        #endif
    }()

    /// Input, unlock, terminal, file transfer, clipboard push, and host app close
    /// exist only in the website edition. The store edition is View Only.
    static var allowsRemoteChanges: Bool { !isAppStoreEdition }

    /// Unified policy instance matching the compile-time Mac distribution channel.
    static var sharedPolicy: VampDistributionPolicy {
        VampDistributionPolicy(
            bundleIdentifier: Bundle.main.bundleIdentifier ?? VampDistributionPolicy.controlMacBundleIdentifier,
            distributionChannel: isAppStoreEdition ? "app-store" : "website",
            isSandboxed: ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        )
    }

    static func allowsAppWindowStreaming(
        to endpoint: ResolvedHostEndpoint?,
        resolvedAddresses: [[UInt8]] = [],
        interfaces: [VampDistributionPolicy.NetworkInterface]? = nil
    ) -> Bool {
        sharedPolicy.allowsAppWindowStreaming(
            toHost: endpoint?.hostname,
            resolvedAddresses: resolvedAddresses,
            interfaces: interfaces
        )
    }

    /// Async Guideline 4.2.7(a) check using live DNS (`getaddrinfo`) and local
    /// interface inspection (`getifaddrs`). Fails closed on App Store builds when
    /// a hostname resolves to a Tailscale address (including `::ffff:100.x.y.z`).
    static func validateAppWindowStreaming(to endpoint: ResolvedHostEndpoint?) async -> Bool {
        await sharedPolicy.validateAppWindowStreaming(toHost: endpoint?.hostname)
    }

    /// Synchronous tailnet check covering `.ts.net`, IPv4 CGNAT `100.64.0.0/10`,
    /// IPv6 `fd7a:115c:a1e0::/48`, and IPv4-mapped IPv6 `::ffff:100.64.0.0/106`.
    static func isTailnetDestination(
        _ host: String,
        resolvedAddresses: [[UInt8]] = []
    ) -> Bool {
        VampDistributionPolicy.isTailnetDestination(host, resolvedAddresses: resolvedAddresses)
    }

    /// Async tailnet check that resolves DNS off the main actor so LAN-looking
    /// hostnames resolving into Tailscale are accurately classified.
    static func resolveIsTailnetDestination(_ host: String) async -> Bool {
        await VampDistributionPolicy.resolveIsTailnetDestination(host)
    }
}
