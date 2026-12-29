import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Distribution channel declared in `Info.plist` under `VampDistributionChannel`.
public enum VampDistributionChannel: Equatable, Hashable, Sendable {
    case website
    case appStore
    case testFlight
    case custom(String)

    public init?(rawValue: String?) {
        guard let trimmed = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        switch trimmed {
        case "website":
            self = .website
        case "app-store":
            self = .appStore
        case "testflight":
            self = .testFlight
        default:
            self = .custom(trimmed)
        }
    }

    public var rawValue: String {
        switch self {
        case .website: return "website"
        case .appStore: return "app-store"
        case .testFlight: return "testflight"
        case .custom(let value): return value
        }
    }
}

/// Single source of truth for distribution channel identity, store branding, private-network
/// address validation (LAN + Tailscale, including IPv4-mapped IPv6 `::ffff:` unwrapping),
/// and App Store Guideline 4.2.7 app-window streaming restrictions.
public struct VampDistributionPolicy: Equatable, Hashable, Sendable {
    public static let streamBundleIdentifier = "com.mesutcy.remotedesktop.stream"
    public static let controlIOSBundleIdentifier = "com.mesutcy.remotedesktop.ios"
    public static let controlMacBundleIdentifier = "com.mesutcy.remotedesktop.macclient"
    public static let syncHostBundleIdentifier = "com.mesutcy.remotedesktop.host"

    public let bundleIdentifier: String?
    public let distributionChannel: String?
    public let isSandboxed: Bool

    public init(
        bundleIdentifier: String?,
        distributionChannel: String?,
        isSandboxed: Bool = false
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.distributionChannel = distributionChannel
        self.isSandboxed = isSandboxed
    }

    public static var current: VampDistributionPolicy {
        let infoChannel = Bundle.main.object(forInfoDictionaryKey: "VampDistributionChannel") as? String
        let sandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
        #if VAMP_APP_STORE
        let effectiveChannel = infoChannel ?? "app-store"
        #else
        let effectiveChannel = infoChannel
        #endif
        return VampDistributionPolicy(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            distributionChannel: effectiveChannel,
            isSandboxed: sandboxed
        )
    }

    public var channel: VampDistributionChannel? {
        VampDistributionChannel(rawValue: distributionChannel)
    }

    /// True only for the shipped App Store edition (`app-store`).
    public var isAppStoreEdition: Bool {
        distributionChannel == "app-store"
    }

    /// True for store-signed TestFlight betas (`testflight`).
    public var isTestFlightEdition: Bool {
        distributionChannel == "testflight"
    }

    /// True for builds headed to the App Store listing, TestFlight betas included:
    /// they carry store branding and the store-only feature gates.
    public var isStoreDistribution: Bool {
        switch distributionChannel {
        case "app-store", "testflight":
            return true
        default:
            return false
        }
    }

    /// Only the shipped App Store edition sells Vamp Pro. TestFlight betas and
    /// website/sideload builds stream without the daily cap.
    public var enforcesProUnlock: Bool {
        isAppStoreEdition
    }

    /// Sandboxed Mac host policy: an actual App Sandbox container always wins over the
    /// distribution label.
    public var isSandboxedHostDistribution: Bool {
        isAppStoreEdition || isSandboxed
    }

    /// Input, unlock, terminal, file transfer, clipboard push, and host app close
    /// exist only in direct/website editions; App Store editions are View Only.
    public var allowsRemoteChanges: Bool {
        !isAppStoreEdition
    }

    public var syncName: String { "Vamp Sync" }
    public var streamName: String { isStoreDistribution ? "App Stream" : "Vamp Stream" }

    /// Store Stream connects to physical LAN peers or private Tailscale peers.
    public var requiresPrivateNetwork: Bool {
        Self.requiresPrivateNetwork(
            bundleIdentifier: bundleIdentifier,
            distributionChannel: distributionChannel
        )
    }

    public static func requiresPrivateNetwork(
        bundleIdentifier: String?,
        distributionChannel: String?
    ) -> Bool {
        bundleIdentifier == streamBundleIdentifier && distributionChannel == "app-store"
    }

    // MARK: - Network Interface & Error Types

    public struct NotOnPrivateNetwork: LocalizedError, Sendable {
        public var errorDescription: String? {
            "Connect to your own Mac on the same Wi-Fi or Ethernet network, or connect both devices to your private Tailscale network."
        }
        public init() {}
    }

    public struct NetworkInterface: Equatable, Hashable, Sendable {
        public let name: String
        public let address: [UInt8]
        public let netmask: [UInt8]
        public let isUp: Bool

        public init(name: String, address: [UInt8], netmask: [UInt8] = [], isUp: Bool) {
            self.name = name
            self.address = address
            self.netmask = netmask
            self.isUp = isUp
        }
    }

    // MARK: - Address Classification & Normalization

    /// Unwraps an IPv4-mapped IPv6 address (`::ffff:0:0/96`) into its canonical 4-byte
    /// IPv4 form so Tailscale, loopback, multicast, and LAN subnet checks cannot be bypassed
    /// via IPv6-mapped IPv4 notation (e.g. `::ffff:100.90.80.2` or `::ffff:127.0.0.1`).
    public static func normalizedAddress(_ address: [UInt8]) -> [UInt8] {
        if address.count == 16,
           address[0..<10].allSatisfy({ $0 == 0 }),
           address[10] == 0xff,
           address[11] == 0xff {
            return Array(address[12..<16])
        }
        return address
    }

    /// Parses a literal IPv4, IPv6, or bracketed/zone-qualified IP string into raw bytes
    /// (4 bytes for IPv4, 16 bytes for IPv6). Returns `nil` for DNS hostnames.
    public static func parseLiteralIPAddress(_ host: String) -> [UInt8]? {
        #if canImport(Darwin) || canImport(Glibc)
        let candidate = sanitizeHostForIPParsing(host)
        guard !candidate.isEmpty else { return nil }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, candidate, &ipv4) == 1 {
            return withUnsafeBytes(of: &ipv4) { Array($0) }
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, candidate, &ipv6) == 1 {
            return withUnsafeBytes(of: &ipv6) { Array($0) }
        }
        #endif
        return nil
    }

    /// True if `address` is in Tailscale's CGNAT IPv4 range (`100.64.0.0/10`),
    /// Tailscale's ULA IPv6 prefix (`fd7a:115c:a1e0::/48`), or an IPv4-mapped IPv6
    /// representation of Tailscale's IPv4 range (`::ffff:100.64.0.0/106`).
    public static func isTailscaleAddress(_ address: [UInt8]) -> Bool {
        let normalized = normalizedAddress(address)
        if normalized.count == 4 {
            return normalized[0] == 100 && (64...127).contains(normalized[1])
        }
        return normalized.count == 16 && normalized.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }

    /// Literal-IP-only Tailscale check (never trusts a DNS suffix without resolution).
    /// Handles IPv4, IPv6, bracketed IPv6, and IPv4-mapped IPv6 (`::ffff:100.x.y.z`).
    public static func isTailscaleHost(_ host: String) -> Bool {
        guard let bytes = parseLiteralIPAddress(host) else { return false }
        return isTailscaleAddress(bytes)
    }

    /// `host` can only be reached over Tailscale and this device has no Tailscale connection.
    /// Explains a failure that already happened; never a reason to refuse trying.
    public static func isTailscaleOff(for host: String, interfaces: [NetworkInterface] = currentNetworkInterfaces()) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard isTailscaleHost(host) || name.hasSuffix(".ts.net") else { return false }
        return !interfaces.contains { $0.isUp && isTailscaleAddress($0.address) }
    }

    /// Pure byte-level check shared by IPv4 and IPv6 interface matching.
    /// Unwraps IPv4-mapped IPv6 addresses before matching so they cannot evade IPv4 guards.
    public static func isOnSubnet(address: [UInt8], localAddress: [UInt8], netmask: [UInt8]) -> Bool {
        let addr = normalizedAddress(address)
        let local = normalizedAddress(localAddress)
        let mask: [UInt8]
        if addr.count == 4 && netmask.count == 16 {
            guard netmask[0..<12].allSatisfy({ $0 == 0xff }) else { return false }
            mask = Array(netmask[12..<16])
        } else {
            mask = netmask
        }

        guard [4, 16].contains(addr.count), local.count == addr.count,
              mask.count == addr.count, mask.contains(where: { $0 != 0 }),
              addr != local else { return false }

        if addr.count == 4 {
            guard addr[0] != 0, addr[0] != 127, addr[0] < 224,
                  // Tailscale peers use the active-tunnel check instead.
                  !(addr[0] == 100 && (64...127).contains(addr[1])),
                  zip(addr, mask).contains(where: { ($0 & ~$1) != ~$1 }) else { return false }
        } else {
            guard addr[0] != 0xff,
                  addr.contains(where: { $0 != 0 }),
                  !isIPv6Loopback(addr) else { return false }
        }
        return zip(zip(addr, local), mask).allSatisfy { pair, maskByte in
            (pair.0 & maskByte) == (pair.1 & maskByte)
        }
    }

    public static func permits(address: [UInt8], interfaces: [NetworkInterface]) -> Bool {
        permittedInterface(for: address, interfaces: interfaces) != nil
    }

    /// True if `address` is reachable directly on an active physical `en*` LAN subnet
    /// (excluding Tailscale, loopback, multicast, self, and VPN tunnels).
    public static func isOnPhysicalLAN(address: [UInt8], interfaces: [NetworkInterface]) -> Bool {
        let normalized = normalizedAddress(address)
        guard !isTailscaleAddress(normalized),
              !interfaces.contains(where: { $0.isUp && normalizedAddress($0.address) == normalized }) else {
            return false
        }
        return interfaces.contains {
            $0.isUp && $0.name.hasPrefix("en")
                && isOnSubnet(address: normalized, localAddress: $0.address, netmask: $0.netmask)
        }
    }

    /// True if `address` is a Tailscale peer reachable over an active local `utun`/`tun`
    /// interface carrying a Tailscale address (excluding self).
    public static func isOnActiveTailnet(address: [UInt8], interfaces: [NetworkInterface]) -> Bool {
        let normalized = normalizedAddress(address)
        guard isTailscaleAddress(normalized),
              !interfaces.contains(where: { $0.isUp && normalizedAddress($0.address) == normalized }) else {
            return false
        }
        return interfaces.contains {
            $0.isUp && ($0.name.hasPrefix("utun") || $0.name.hasPrefix("tun"))
                && isTailscaleAddress($0.address) && normalizedAddress($0.address) != normalized
        }
    }

    /// Prefer an allowed IPv4 DNS answer (including IPv4-mapped IPv6 normalized to IPv4),
    /// retaining IPv6 for hosts without an IPv4 answer.
    public static func preferredAddress(from addresses: [[UInt8]], interfaces: [NetworkInterface]) -> [UInt8]? {
        let allowed = addresses.filter { permits(address: $0, interfaces: interfaces) }
        return allowed.first(where: { normalizedAddress($0).count == 4 }) ?? allowed.first
    }

    // MARK: - App Store Guideline 4.2.7 App-Window Streaming Validation

    /// Synchronous tailnet destination classifier for a host name or literal address.
    /// Catches `.ts.net`, IPv4 CGNAT `100.64.0.0/10`, IPv6 `fd7a:115c:a1e0::/48`, and
    /// IPv4-mapped IPv6 `::ffff:100.64.0.0/106`.
    public static func isTailnetDestination(_ host: String) -> Bool {
        isTailnetDestination(host, resolvedAddresses: [])
    }

    /// Pure tailnet destination classifier combining host string checks and pre-resolved
    /// IPv4/IPv6 addresses (including IPv4-mapped IPv6 `::ffff:`).
    public static func isTailnetDestination(_ host: String, resolvedAddresses: [[UInt8]]) -> Bool {
        let name = canonicalHostName(host)
        if name.isEmpty {
            return resolvedAddresses.contains(where: { isTailscaleAddress($0) })
        }
        if name.hasSuffix(".ts.net") {
            return true
        }
        if let literal = parseLiteralIPAddress(name) {
            return isTailscaleAddress(literal)
        }
        if resolvedAddresses.contains(where: { isTailscaleAddress($0) }) {
            return true
        }
        return false
    }

    /// Async tailnet destination classifier that performs real DNS resolution (`getaddrinfo`)
    /// and local interface inspection (`getifaddrs`) off the caller's actor so a LAN-looking
    /// hostname (e.g. `mac.home`) that resolves to a Tailscale IPv4/IPv6/`::ffff:` address
    /// cannot bypass Guideline 4.2.7.
    public static func resolveIsTailnetDestination(_ host: String) async -> Bool {
        if isTailnetDestination(host) {
            return true
        }
        return await Task.detached(priority: .utility) {
            let resolved = resolveAddresses(for: host)
            if resolved.contains(where: { isTailscaleAddress($0) }) {
                return true
            }
            let interfaces = currentNetworkInterfaces()
            return resolved.contains(where: { isOnActiveTailnet(address: $0, interfaces: interfaces) })
        }.value
    }

    /// Synchronous Guideline 4.2.7(a) check: direct/website builds always allow app-window
    /// streaming; App Store builds refuse missing hosts and any Tailscale host or resolved
    /// Tailscale address. When `interfaces` is supplied, also verifies the resolved address
    /// sits on an active physical LAN `en*` interface.
    public func allowsAppWindowStreaming(
        toHost host: String?,
        resolvedAddresses: [[UInt8]] = [],
        interfaces: [NetworkInterface]? = nil
    ) -> Bool {
        guard isAppStoreEdition else { return true }
        guard let host, !Self.canonicalHostName(host).isEmpty else { return false }
        if Self.isTailnetDestination(host, resolvedAddresses: resolvedAddresses) {
            return false
        }
        if let interfaces {
            let candidates: [[UInt8]]
            if !resolvedAddresses.isEmpty {
                candidates = resolvedAddresses
            } else if let literal = Self.parseLiteralIPAddress(host) {
                candidates = [literal]
            } else {
                return false
            }
            return candidates.contains(where: { Self.isOnPhysicalLAN(address: $0, interfaces: interfaces) })
        }
        return true
    }

    /// Async Guideline 4.2.7(a) check using live `getaddrinfo` DNS resolution and `getifaddrs`
    /// local interface verification. Fails closed on App Store builds if DNS fails, resolves
    /// to any Tailscale address (including `::ffff:` IPv4-mapped IPv6), or is not on an
    /// active physical LAN (`en*`) interface.
    public func validateAppWindowStreaming(toHost host: String?) async -> Bool {
        guard isAppStoreEdition else { return true }
        guard let host, !Self.canonicalHostName(host).isEmpty else { return false }
        if Self.isTailnetDestination(host) {
            return false
        }
        return await Task.detached(priority: .utility) {
            let resolved = Self.resolveAddresses(for: host)
            guard !resolved.isEmpty else { return false }
            if resolved.contains(where: { Self.isTailscaleAddress($0) }) {
                return false
            }
            let interfaces = Self.currentNetworkInterfaces()
            return resolved.contains(where: { Self.isOnPhysicalLAN(address: $0, interfaces: interfaces) })
        }.value
    }

    /// Convenience static wrapper against `VampDistributionPolicy.current`.
    public static func allowsAppWindowStreaming(
        toHost host: String?,
        resolvedAddresses: [[UInt8]] = [],
        interfaces: [NetworkInterface]? = nil
    ) -> Bool {
        current.allowsAppWindowStreaming(
            toHost: host,
            resolvedAddresses: resolvedAddresses,
            interfaces: interfaces
        )
    }

    /// Convenience static async wrapper against `VampDistributionPolicy.current`.
    public static func validateAppWindowStreaming(toHost host: String?) async -> Bool {
        await current.validateAppWindowStreaming(toHost: host)
    }

    // MARK: - Live DNS (`getaddrinfo`) & Interface (`getifaddrs`) Resolution

    /// Resolves once and returns a numeric address, so the actual connection uses the
    /// private address that was checked, including MagicDNS names and IPv4-mapped IPv6.
    public static func validatedHost(_ host: String) async throws -> String {
        try await Task.detached(priority: .utility) {
            try resolvePrivateHost(host)
        }.value
    }

    /// Enumerates local network interfaces using `getifaddrs`.
    public static func currentNetworkInterfaces() -> [NetworkInterface] {
        #if canImport(Darwin) || canImport(Glibc)
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        var result: [NetworkInterface] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let address = current.pointee.ifa_addr,
                  let bytes = addressBytes(address) else { continue }
            result.append(NetworkInterface(
                name: String(cString: current.pointee.ifa_name),
                address: bytes,
                netmask: current.pointee.ifa_netmask.flatMap { addressBytes($0) } ?? [],
                isUp: current.pointee.ifa_flags & UInt32(IFF_UP) != 0
            ))
        }
        return result
        #else
        return []
        #endif
    }

    /// Resolves `host` via `getaddrinfo` into raw IPv4 (4-byte) and IPv6 (16-byte) addresses.
    public static func resolveAddresses(for host: String) -> [[UInt8]] {
        #if canImport(Darwin) || canImport(Glibc)
        let candidate = sanitizeHostForResolution(host)
        guard !candidate.isEmpty else { return [] }
        var resolved: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        guard getaddrinfo(candidate, nil, &hints, &resolved) == 0, let resolved else {
            return []
        }
        defer { freeaddrinfo(resolved) }

        var addresses: [[UInt8]] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = resolved
        while let entry = cursor {
            cursor = entry.pointee.ai_next
            if let address = entry.pointee.ai_addr, let bytes = addressBytes(address) {
                addresses.append(bytes)
            }
        }
        return addresses
        #else
        return []
        #endif
    }

    // MARK: - Private Helpers

    private static func permittedInterface(
        for address: [UInt8],
        interfaces: [NetworkInterface]
    ) -> NetworkInterface? {
        let normalized = normalizedAddress(address)
        guard !interfaces.contains(where: { $0.isUp && normalizedAddress($0.address) == normalized }) else {
            return nil
        }
        if isTailscaleAddress(normalized) {
            // A CGNAT address or DNS suffix alone is insufficient. Require an
            // active private tunnel carrying a Tailscale address on this device.
            return interfaces.first {
                $0.isUp && ($0.name.hasPrefix("utun") || $0.name.hasPrefix("tun"))
                    && isTailscaleAddress($0.address) && normalizedAddress($0.address) != normalized
            }
        }
        return interfaces.first {
            $0.isUp && $0.name.hasPrefix("en")
                && isOnSubnet(address: normalized, localAddress: $0.address, netmask: $0.netmask)
        }
    }

    private static func resolvePrivateHost(_ host: String) throws -> String {
        #if canImport(Darwin) || canImport(Glibc)
        let networkInterfaces = currentNetworkInterfaces()
        guard !networkInterfaces.isEmpty else { throw NotOnPrivateNetwork() }

        let candidate = sanitizeHostForResolution(host)
        guard !candidate.isEmpty else { throw NotOnPrivateNetwork() }

        var resolved: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #else
        hints.ai_socktype = SOCK_STREAM
        #endif
        guard getaddrinfo(candidate, nil, &hints, &resolved) == 0, let resolved else {
            throw NotOnPrivateNetwork()
        }
        defer { freeaddrinfo(resolved) }

        var entries: [(UnsafeMutablePointer<addrinfo>, [UInt8])] = []
        var destination: UnsafeMutablePointer<addrinfo>? = resolved
        while let entry = destination {
            destination = entry.pointee.ai_next
            if let address = entry.pointee.ai_addr, let bytes = addressBytes(address) {
                entries.append((entry, bytes))
            }
        }

        guard let preferred = preferredAddress(from: entries.map(\.1), interfaces: networkInterfaces),
              let (entry, bytes) = entries.first(where: { $0.1 == preferred }),
              let address = entry.pointee.ai_addr,
              let allowed = permittedInterface(for: bytes, interfaces: networkInterfaces) else {
            throw NotOnPrivateNetwork()
        }

        // Unwrap IPv4-mapped IPv6 (`::ffff:a.b.c.d`) to canonical IPv4 dotted quad.
        let normalized = normalizedAddress(bytes)
        if bytes.count == 16 && normalized.count == 4 {
            return normalized.map(String.init).joined(separator: ".")
        }

        var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(
            address,
            entry.pointee.ai_addrlen,
            &numeric,
            socklen_t(numeric.count),
            nil,
            0,
            NI_NUMERICHOST
        ) == 0 else {
            throw NotOnPrivateNetwork()
        }
        let result = String(cString: numeric)
        if bytes.count == 16, bytes[0] == 0xfe, bytes[1] & 0xc0 == 0x80 {
            // Link-local IPv6 needs the physical interface's scope.
            return result.components(separatedBy: "%")[0] + "%" + allowed.name
        }
        return result
        #else
        throw NotOnPrivateNetwork()
        #endif
    }

    private static func isIPv6Loopback(_ address: [UInt8]) -> Bool {
        address.count == 16 && address[0..<15].allSatisfy({ $0 == 0 }) && address[15] == 1
    }

    private static func canonicalHostName(_ host: String) -> String {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasPrefix("[") && name.hasSuffix("]") {
            name = String(name.dropFirst().dropLast())
        }
        while name.hasSuffix(".") {
            name.removeLast()
        }
        return name
    }

    private static func sanitizeHostForResolution(_ host: String) -> String {
        var candidate = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("[") && candidate.hasSuffix("]") {
            candidate = String(candidate.dropFirst().dropLast())
        }
        return candidate
    }

    private static func sanitizeHostForIPParsing(_ host: String) -> String {
        var candidate = sanitizeHostForResolution(host)
        if let zoneIndex = candidate.firstIndex(of: "%") {
            candidate = String(candidate[..<zoneIndex])
        }
        return candidate
    }

    #if canImport(Darwin) || canImport(Glibc)
    private static func addressBytes(_ address: UnsafePointer<sockaddr>) -> [UInt8]? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            return withUnsafeBytes(of: &value) { Array($0) }
        case AF_INET6:
            var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            return withUnsafeBytes(of: &value) { Array($0) }
        default:
            return nil
        }
    }
    #endif
}
