import Foundation
import SharedModels
import os

/// Result of a trust evaluation for an incoming connection.
public enum TrustEvaluation: Sendable, Hashable {
    /// Peer is trusted — proceed with session.
    case trusted
    /// Peer is unknown — host must approve.
    case requiresApproval(peerID: UUID, displayName: String, fingerprint: String)
    /// Peer has been explicitly revoked.
    case revoked(peerID: UUID)
    /// A known peer ID presented a different key. Treat as possible MITM —
    /// do not offer a casual Allow prompt.
    case fingerprintChanged(peerID: UUID, displayName: String, previousFingerprint: String, newFingerprint: String)
    /// Fingerprint is missing or not a 64-character SHA-256 hex digest.
    case invalidIdentity
    /// The trusted-device store could not be read. Nothing can be decided, so nothing is trusted.
    case storeUnavailable
}

/// Manages the trust decision flow for incoming connections.
/// Sits between the signaling layer and session setup.
///
/// Future certificate pinning: when TLS certificates are added,
/// call `evaluateFingerprint(_:for:)` with the peer's certificate
/// SHA-256 fingerprint to verify it matches the stored value.
public actor PeerTrustGate {

    private let store: PersistentTrustedPeerStore
    private let logger = Logger(subsystem: "com.remotedesktop.permissions", category: "TrustGate")

    /// Tracks whether a prompt is currently pending, to prevent concurrent evaluations
    /// from racing (TOCTOU mitigation).
    private var pendingPromptPeerID: UUID?

    /// Callback invoked on MainActor when approval is needed.
    /// The host UI presents a prompt and returns true to approve, false to deny.
    /// The final `wasRevoked` flag marks a pairing attempt from a previously
    /// revoked device so the host banner can call that history out.
    public var approvalHandler: (@MainActor @Sendable (UUID, String, String, Bool) async -> Bool)?

    /// Last deny reason for the UI/event log. Consumed by the session coordinator.
    public private(set) var lastDenialReason: String?

    public init(store: PersistentTrustedPeerStore) {
        self.store = store
    }

    /// Set the approval handler callback.
    public func setApprovalHandler(_ handler: (@MainActor @Sendable (UUID, String, String, Bool) async -> Bool)?) {
        self.approvalHandler = handler
    }

    /// Evaluate trust for a connecting peer.
    public func evaluate(peerID: UUID, displayName: String, fingerprint: String) async -> TrustEvaluation {
        guard PublicKeyFingerprint.isValid(fingerprint) else {
            logger.warning("evaluate: malformed fingerprint from peer \(peerID.uuidString, privacy: .public) — rejected")
            lastDenialReason = "Rejected \(displayName): identity fingerprint is not a valid SHA-256 digest"
            return .invalidIdentity
        }
        do {
            let allPeers = try await store.allPeers()
            if let existing = allPeers.first(where: { $0.id == peerID }) {
                if existing.isRevoked {
                    return .revoked(peerID: peerID)
                }
                // Trusted — verify fingerprint matches (certificate pinning hook)
                if existing.fingerprint == fingerprint {
                    // Updating lastSeenAt is non-critical metadata; a transient write failure
                    // (e.g. low disk space) must never lock out an already-trusted device.
                    do {
                        try await store.updateLastSeen(peerID: peerID)
                    } catch {
                        logger.warning("evaluate: failed to update lastSeenAt for trusted peer \(peerID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                    return .trusted
                }
                logger.error("Fingerprint change for peer \(peerID.uuidString, privacy: .public) — refusing automatic re-pair")
                lastDenialReason = "Rejected \(displayName): identity key changed. Forget the old device in Paired Devices, then approve a new pairing after verifying the fingerprint."
                return .fingerprintChanged(
                    peerID: peerID,
                    displayName: displayName,
                    previousFingerprint: existing.fingerprint,
                    newFingerprint: fingerprint
                )
            }
            if let existing = allPeers.first(where: { $0.fingerprint == fingerprint }) {
                if existing.isRevoked {
                    return .revoked(peerID: existing.id)
                }
                // Same key, different peerID/name — auto-trusted because the
                // fingerprint is cryptographically bound to the key. Surface it so a
                // silent identifier/name rebind is at least auditable.
                logger.notice("Trusted peer rebind: fingerprint matches existing peer \(existing.id.uuidString, privacy: .public) under new id \(peerID.uuidString, privacy: .public) name=\(displayName, privacy: .public)")
                do {
                    try await store.trustPeer(
                        TrustedPeer(
                            id: peerID,
                            displayName: displayName,
                            fingerprint: fingerprint,
                            trustedAt: existing.trustedAt,
                            lastSeenAt: Date(),
                            isRevoked: false
                        )
                    )
                } catch {
                    logger.warning("evaluate: failed to persist trusted peer rebind for \(peerID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                return .trusted
            }
            return .requiresApproval(peerID: peerID, displayName: displayName, fingerprint: fingerprint)
        } catch {
            // A read failure used to become an approval prompt, so a revoked device could be
            // approved again. Refuse until the store can be read.
            logger.error("evaluate: trusted-peer store unreadable — refusing \(peerID.uuidString, privacy: .public)")
            lastDenialReason = "Couldn’t read the list of trusted devices. Try again."
            return .storeUnavailable
        }
    }

    /// Full evaluate-and-prompt flow: evaluates trust, prompts if needed, persists decision.
    /// Returns true if the peer is now trusted and the session should proceed.
    ///
    /// Only one approval prompt can be active at a time. If another peer tries to connect
    /// while a prompt is pending, it is rejected immediately.
    public func evaluateAndPrompt(peerID: UUID, displayName: String, fingerprint: String) async -> Bool {
        let result = await evaluate(peerID: peerID, displayName: displayName, fingerprint: fingerprint)
        switch result {
        case .trusted:
            return true
        case .revoked, .requiresApproval:
            // A revoked device scanning the pairing QR again used to be denied
            // silently — the host showed nothing and the client hung forever,
            // and the only escape was finding "Re-trust" buried in Paired
            // Devices. Surface an explicit host approval instead: revocation
            // still decides nothing on its own, the operator must click
            // Approve on a banner that calls out the revoked history.
            var wasRevoked = false
            var promptID = peerID
            var promptName = displayName
            var promptFingerprint = fingerprint
            if case .requiresApproval(let id, let name, let fp) = result {
                promptID = id
                promptName = name
                promptFingerprint = fp
            } else {
                wasRevoked = true
            }

            // Prevent concurrent prompts (TOCTOU guard)
            guard pendingPromptPeerID == nil else {
                return false
            }
            let token = UUID()
            pendingPromptPeerID = promptID
            pendingPromptToken = token
            defer {
                if pendingPromptToken == token {
                    pendingPromptPeerID = nil
                    pendingPromptToken = nil
                }
            }

            guard let handler = approvalHandler else {
                logger.warning("evaluateAndPrompt: approvalHandler is nil — peer \(promptID.uuidString, privacy: .public) rejected silently")
                if wasRevoked {
                    lastDenialReason = "Rejected \(promptName): this device was previously revoked"
                }
                return false
            }
            let approved = await handler(promptID, promptName, promptFingerprint, wasRevoked)
            guard approved else {
                if wasRevoked {
                    lastDenialReason = "Rejected \(promptName): this device was previously revoked and re-approval was denied"
                }
                return false
            }
            // trustPeer upserts by fingerprint, so re-approving a revoked device
            // clears the revocation instead of leaving a duplicate record.
            let peer = TrustedPeer(id: promptID, displayName: promptName, fingerprint: promptFingerprint)
            do {
                try await store.trustPeer(peer)
            } catch {
                // An approval that cannot be saved is not an approval: the session would start
                // now and the device would be asked again on every reconnect. Refuse it.
                logger.error("Failed to persist approved peer \(promptID.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                lastDenialReason = "Couldn’t save this device as trusted, so the connection was not allowed. Check the disk and try again."
                return false
            }
            if wasRevoked {
                logger.notice("Previously revoked device re-approved by the host operator: \(promptName, privacy: .public)")
            }
            return true
        case .invalidIdentity, .fingerprintChanged:
            return false
        case .storeUnavailable:
            return false
        }
    }

    private var pendingPromptToken: UUID?

    /// Cancel any pending approval prompt, clearing `pendingPromptPeerID` so
    /// future connections aren't silently rejected.
    public func cancelPendingPrompt() {
        pendingPromptPeerID = nil
        pendingPromptToken = nil
    }

    /// Verify that a fingerprint matches a previously stored trusted peer.
    /// Use this when certificate pinning is implemented.
    public func evaluateFingerprint(_ fingerprint: String, for peerID: UUID) async -> Bool {
        do {
            let allPeers = try await store.allPeers()
            guard let peer = allPeers.first(where: { $0.id == peerID && !$0.isRevoked }) else {
                return false
            }
            return peer.fingerprint == fingerprint
        } catch {
            return false
        }
    }
}
