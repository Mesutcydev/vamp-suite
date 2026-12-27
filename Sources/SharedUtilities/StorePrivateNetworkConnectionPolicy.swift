import Foundation
import SharedModels

/// Store Stream connects to physical LAN peers or private Tailscale peers.
/// Pairing and host identity verification still run after this network check.
///
/// Preserved as a backward-compatible facade delegating to `VampDistributionPolicy`.
public enum StorePrivateNetworkConnectionPolicy {
    public typealias NotOnPrivateNetwork = VampDistributionPolicy.NotOnPrivateNetwork
    public typealias NetworkInterface = VampDistributionPolicy.NetworkInterface

    public static var requiresPrivateNetwork: Bool {
        VampDistributionPolicy.current.requiresPrivateNetwork
    }

    public static func requiresPrivateNetwork(bundleIdentifier: String?, distributionChannel: String?) -> Bool {
        VampDistributionPolicy.requiresPrivateNetwork(
            bundleIdentifier: bundleIdentifier,
            distributionChannel: distributionChannel
        )
    }

    /// Resolves once and returns a numeric address, so the actual connection
    /// uses the private address that was checked, including MagicDNS names.
    public static func validatedHost(_ host: String) async throws -> String {
        try await VampDistributionPolicy.validatedHost(host)
    }

    public static func permits(address: [UInt8], interfaces: [NetworkInterface]) -> Bool {
        VampDistributionPolicy.permits(address: address, interfaces: interfaces)
    }

    /// The HTTP Assistant/Companion hosts advertise IPv4 listeners. Prefer an
    /// allowed IPv4 DNS answer, retaining IPv6 for hosts without an IPv4 answer.
    public static func preferredAddress(from addresses: [[UInt8]], interfaces: [NetworkInterface]) -> [UInt8]? {
        VampDistributionPolicy.preferredAddress(from: addresses, interfaces: interfaces)
    }

    public static func isTailscaleAddress(_ address: [UInt8]) -> Bool {
        VampDistributionPolicy.isTailscaleAddress(address)
    }

    public static func isTailscaleHost(_ host: String) -> Bool {
        VampDistributionPolicy.isTailscaleHost(host)
    }

    /// Pure byte-level check shared by IPv4 and IPv6 interface matching.
    public static func isOnSubnet(address: [UInt8], localAddress: [UInt8], netmask: [UInt8]) -> Bool {
        VampDistributionPolicy.isOnSubnet(address: address, localAddress: localAddress, netmask: netmask)
    }
}
