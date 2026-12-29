import Diagnostics
import Discovery
import Foundation
import Network
import SharedModels
import SharedUtilities

/// What one saved Mac answered, from the outside in.
enum MacReachability: String, Equatable, Sendable {
    case ready, readyToPair, differentIdentity, encryptedPortClosed, notListening, noAnswer, tailscaleOff, localNetworkOff, outsidePrivateNetwork

    var isGood: Bool { self == .ready || self == .readyToPair }

    var title: String {
        switch self {
        case .ready: "Ready to connect"
        case .readyToPair: "Answers, not paired yet"
        case .differentIdentity: "Not the Mac you paired"
        case .encryptedPortClosed: "Encrypted port is closed"
        case .notListening: "Vamp Sync isn't running"
        case .noAnswer: "No answer"
        case .tailscaleOff: "Tailscale is off"
        case .localNetworkOff: "Local Network is off"
        case .outsidePrivateNetwork: "Not on your network"
        }
    }

    /// What to do about it.
    var advice: String {
        switch self {
        case .ready: "Vamp Sync answered and proved it is the Mac you paired."
        case .readyToPair: "Vamp Sync answered. Connect to pair with it."
        case .differentIdentity: "Vamp Sync answered, but not with the identity saved here. If you reinstalled it or moved to a new Mac, remove this Mac and pair again. Otherwise don't."
        case .encryptedPortClosed: "Vamp Sync answered, but its encrypted port 9473 did not open. Quit and reopen Vamp Sync on that Mac."
        case .notListening: "The Mac is on, but nothing is listening for Vamp. Open Vamp Sync on that Mac."
        case .noAnswer: "Nothing answered at this address. Check that the Mac is awake, on the same Wi-Fi or on Tailscale, and that its firewall allows Vamp Sync."
        case .tailscaleOff: "This Mac is reached over Tailscale, and Tailscale is off on this device. Turn it on, then check again."
        case .localNetworkOff: "This device isn't letting the app use your network. Turn on Local Network for it in Settings → Privacy & Security."
        case .outsidePrivateNetwork: "This address isn't on your Wi-Fi or Tailscale. Join the same Wi-Fi, or turn on Tailscale on both devices."
        }
    }

    private enum Port { case open, refused, silent, blocked }

    /// Tries the ports a real connection uses, and hangs up as soon as they answer: nothing is
    /// sent, no session starts and nothing is trusted.
    static func check(host: String, port: UInt16, securePort: UInt16, fingerprint: String?, timeout: TimeInterval = 4) async -> MacReachability {
        if let fingerprint, await open(host, securePort, pin: fingerprint, timeout: timeout) == .open { return .ready }
        switch await open(host, port, pin: nil, timeout: timeout) {
        case .blocked: return .localNetworkOff
        case .silent: return VampDistributionPolicy.isTailscaleOff(for: host) ? .tailscaleOff : .noAnswer
        case .refused: return .notListening
        case .open: break
        }
        guard fingerprint != nil else { return .readyToPair }
        // The encrypted handshake failed. Is the port shut, or does somebody else answer it?
        return await open(host, securePort, pin: nil, timeout: timeout) == .open ? .differentIdentity : .encryptedPortClosed
    }

    private static func open(_ host: String, _ port: UInt16, pin: String?, timeout: TimeInterval) async -> Port {
        let probe = BonjourSignalingService()
        probe.connectionPIN = pin
        probe.requireTLS = pin != nil
        defer { probe.disconnect() }
        do {
            try await withTimeout(seconds: timeout) { try await probe.connect(host: host, port: port) }
            return .open
        } catch NWError.posix(.ECONNREFUSED) {
            return .refused
        } catch {
            return probe.localNetworkDenied ? .blocked : .silent
        }
    }
}

/// Settings → Connection diagnostics: checks every Mac in the list, shows the recent breadcrumbs
/// and writes the report. Shared by the iPhone and Mac apps.
@MainActor
final class ClientDiagnostics: ObservableObject {
    struct Check: Identifiable, Equatable {
        let id: String
        let name: String
        let address: String
        let result: MacReachability
    }

    @Published private(set) var checks: [Check] = []
    @Published private(set) var isChecking = false
    @Published private(set) var events: [EventLogItem] = []
    private let environment: ClientAppEnvironment

    init(environment: ClientAppEnvironment) { self.environment = environment }

    func reload() async { events = await environment.eventLogStore.recentItems(limit: 500) }

    func clear() async {
        await environment.eventLogStore.removeAll()
        checks = []
        await reload()
    }

    func checkMacs() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        let hosts = environment.sharedHostsViewModel
        // Saved Macs only: others on the network may belong to somebody else. A saved Mac's Tailscale
        // address is a row of its own that is not marked saved; its identity ties it to the Mac.
        // ponytail: the first 12 addresses, all at once; page through them if anyone keeps more Macs.
        let targets = hosts.hosts
            .map { ($0, hosts.trustedIdentity(matching: $0.endpoint)?.fingerprint) }
            .filter { $0.0.isSaved || $0.1 != nil }
            .prefix(12)
        let found = await withTaskGroup(of: (Int, Check).self) { group in
            for (index, (row, fingerprint)) in targets.enumerated() {
                let id = row.id.uuidString, name = row.title, address = row.endpoint.hostname
                let port = row.endpoint.metadata.signalingPort
                let securePort = row.endpoint.metadata.secureTLSPort ?? RemoteDesktopConstants.defaultTLSSignalingPort
                group.addTask {
                    var host = address
                    if StorePrivateNetworkConnectionPolicy.requiresPrivateNetwork {
                        // The store edition refuses other networks when connecting; say so here too.
                        guard let allowed = try? await StorePrivateNetworkConnectionPolicy.validatedHost(address) else {
                            return (index, Check(id: id, name: name, address: address, result: VampDistributionPolicy.isTailscaleOff(for: address) ? .tailscaleOff : .outsidePrivateNetwork))
                        }
                        host = allowed
                    }
                    let result = await MacReachability.check(host: host, port: port, securePort: securePort, fingerprint: fingerprint)
                    return (index, Check(id: id, name: name, address: address, result: result))
                }
            }
            var all: [(Int, Check)] = []
            for await one in group { all.append(one) }
            return all.sorted { $0.0 < $1.0 }.map(\.1)
        }
        checks = found
        for check in found {
            await environment.eventLogStore.append(EventLogItem(
                severity: check.result.isGood ? .info : .warning, category: "Check",
                message: "\(check.name): \(check.result.title)",
                metadata: ["address": check.address, "result": check.result.rawValue]
            ))
        }
        await reload()
    }

    func report() async throws -> URL {
        let results = checks.enumerated().map { ("check\($0.offset + 1)", "\($0.element.name) at \($0.element.address): \($0.element.result.rawValue)") }
        return try await environment.sessionCoordinator.exportSupportBundle(details: Dictionary(uniqueKeysWithValues: results))
    }
}
