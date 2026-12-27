import Discovery
import Foundation
import SharedUtilities

/// The identity of a Mac that this visionOS client has verified on an earlier
/// connection. A fingerprint that only a Bonjour advertisement claims is never
/// stored here; it must come from a signed host key bundle or a signed answer.
struct VampVisionTrustedHost: Codable, Equatable, Sendable {
    var id: UUID
    var hostname: String
    var port: UInt16
    var displayName: String
    var fingerprint: String
    /// Sticky once this Mac completed the signed key exchange: future connections
    /// must never fall back to the legacy plaintext handshake.
    var requiresSignedKeyExchange: Bool
    var lastVerifiedAt: Date
}

/// A decision the user must make before a first-contact pairing continues.
struct VampVisionPendingHostConfirmation: Identifiable, Equatable, Sendable {
    let id = UUID()
    var hostName: String
    /// The Mac's SHA-256 identity fingerprint to compare with Vamp Sync. Nil when
    /// the Mac runs a Vamp Sync too old to prove its identity before pairing.
    var fingerprint: String?

    var isLegacyHost: Bool { fingerprint == nil }

    /// Fingerprint split into 8-character groups, easier to compare by eye.
    var groupedFingerprint: String {
        guard let fingerprint else { return "" }
        var groups: [String] = []
        var index = fingerprint.startIndex
        while index < fingerprint.endIndex {
            let next = fingerprint.index(index, offsetBy: 8, limitedBy: fingerprint.endIndex) ?? fingerprint.endIndex
            groups.append(String(fingerprint[index..<next]))
            index = next
        }
        return groups.joined(separator: " ")
    }
}

/// Decides how a connection may proceed once the Mac has (or has not) answered
/// the request for its signed key bundle. Mirrors the iOS client policy so a
/// visionOS client cannot be downgraded where the phone client refuses to be.
enum VampVisionHostKeyExchangePolicy {
    /// How long to wait for the bundle from a Mac not known to support the exchange.
    static let unknownHostReplyTimeout: TimeInterval = 3
    /// A Mac that completed signed key exchange before gets longer; no answer fails the connect.
    static let knownHostReplyTimeout: TimeInterval = 10

    enum Reply: Equatable {
        case none
        case invalid
        case verified(fingerprint: String)
    }

    enum Outcome: Equatable {
        case verified(fingerprint: String, needsConfirmation: Bool)
        case legacy(needsConfirmation: Bool)
        case rejected(String)
    }

    static func timeout(for trusted: VampVisionTrustedHost?) -> TimeInterval {
        trusted?.requiresSignedKeyExchange == true ? knownHostReplyTimeout : unknownHostReplyTimeout
    }

    static func evaluate(reply: Reply, trusted: VampVisionTrustedHost?) -> Outcome {
        switch reply {
        case .invalid:
            return .rejected("The Mac's security information could not be verified. Make sure Vamp Sync is up to date, then try again.")
        case .verified(let fingerprint):
            guard let trusted else {
                return .verified(fingerprint: fingerprint, needsConfirmation: true)
            }
            guard trusted.fingerprint == fingerprint else {
                return .rejected("This Mac's identity changed since you last connected. If you reinstalled the Mac host, forget the saved Mac and reconnect; otherwise don't proceed.")
            }
            return .verified(fingerprint: fingerprint, needsConfirmation: false)
        case .none:
            if trusted?.requiresSignedKeyExchange == true {
                return .rejected("This Mac used a verified connection before but did not offer one now, so the connection was stopped. Check that Vamp Sync is open and up to date.")
            }
            return .legacy(needsConfirmation: trusted == nil)
        }
    }
}

/// Persistent pin store for verified Mac identities.
final class VampVisionTrustStore {
    private let defaults: UserDefaults
    private let storageKey = "com.mesutcy.remotedesktop.vision.trustedHosts.v1"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Normalized lowercase SHA-256 fingerprint, or nil if malformed/empty.
    static func normalizedFingerprint(_ value: String?) -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty,
              RemoteDesktopConstants.isValidPublicKeyFingerprint(raw) else {
            return nil
        }
        return raw
    }

    func trustedHost(matching endpoint: ResolvedHostEndpoint) -> VampVisionTrustedHost? {
        let endpointFingerprint = Self.normalizedFingerprint(endpoint.metadata.publicKeyFingerprint)
        let hostname = endpoint.hostname.lowercased()
        return load().first { record in
            if record.id == endpoint.metadata.hostID { return true }
            if let endpointFingerprint, record.fingerprint == endpointFingerprint { return true }
            return record.hostname.lowercased() == hostname && record.port == endpoint.port
        }
    }

    @discardableResult
    func recordVerifiedIdentity(
        endpoint: ResolvedHostEndpoint,
        hostID: UUID,
        publicKeyFingerprint: String,
        signedKeyExchange: Bool
    ) -> VampVisionTrustedHost? {
        guard let fingerprint = Self.normalizedFingerprint(publicKeyFingerprint) else { return nil }
        var records = load()
        let hostname = endpoint.hostname.lowercased()
        let prior = records.first { record in
            record.id == hostID
                || record.id == endpoint.metadata.hostID
                || record.fingerprint == fingerprint
                || (record.hostname.lowercased() == hostname && record.port == endpoint.port)
        }
        // Never overwrite a pinned identity with a different key from a verified
        // path: a changed key at the same address is an explicit rejection.
        if let prior, prior.fingerprint != fingerprint {
            return nil
        }
        let alreadySigned = prior?.fingerprint == fingerprint && prior?.requiresSignedKeyExchange == true
        let record = VampVisionTrustedHost(
            id: hostID,
            hostname: endpoint.hostname,
            port: endpoint.port,
            displayName: endpoint.metadata.displayName,
            fingerprint: fingerprint,
            requiresSignedKeyExchange: signedKeyExchange || alreadySigned,
            lastVerifiedAt: Date()
        )
        records.removeAll { existing in
            existing.id == hostID
                || existing.id == endpoint.metadata.hostID
                || existing.fingerprint == fingerprint
                || (existing.hostname.lowercased() == hostname && existing.port == endpoint.port)
        }
        records.append(record)
        save(records)
        return record
    }

    func forget(matching endpoint: ResolvedHostEndpoint) {
        let hostname = endpoint.hostname.lowercased()
        let endpointFingerprint = Self.normalizedFingerprint(endpoint.metadata.publicKeyFingerprint)
        let records = load().filter { record in
            if record.id == endpoint.metadata.hostID { return false }
            if let endpointFingerprint, record.fingerprint == endpointFingerprint { return false }
            if record.hostname.lowercased() == hostname && record.port == endpoint.port { return false }
            return true
        }
        save(records)
    }

    private func load() -> [VampVisionTrustedHost] {
        guard let data = defaults.data(forKey: storageKey),
              let records = try? decoder.decode([VampVisionTrustedHost].self, from: data) else {
            return []
        }
        return records
    }

    private func save(_ records: [VampVisionTrustedHost]) {
        guard let data = try? encoder.encode(records) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
