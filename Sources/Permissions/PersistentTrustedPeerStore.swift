import Foundation
import os
import SharedModels

/// Concrete file-backed trusted peer store using JSON persistence.
/// Stores trusted peers in a JSON file inside the app's Application Support directory.
///
/// Architecture note: The `fingerprint` field on `TrustedPeer` is designed to hold
/// a SHA-256 hash of the peer's public key (or certificate). Currently populated with
/// a placeholder identity string; when certificate pinning is added, replace it with
/// the actual key fingerprint and verify on every connection.
public actor PersistentTrustedPeerStore: TrustedPeerStoreProtocol {
    private let logger = Logger(subsystem: "com.remotedesktop.permissions", category: "TrustedPeerStore")

    private var peers: [TrustedPeer] = []
    private let fileURL: URL
    private var loaded = false
    private var activeLoadTask: Task<Data?, Error>?

    public init(directory: URL? = nil) {
        let dir = directory ?? PersistentTrustedPeerStore.defaultDirectory
        self.fileURL = dir.appendingPathComponent("trusted_peers.json")
    }

    // MARK: - TrustedPeerStoreProtocol

    public func trustedPeers() async throws -> [TrustedPeer] {
        try await loadIfNeeded()
        return peers.filter { !$0.isRevoked }
    }

    public func trustPeer(_ peer: TrustedPeer) async throws {
        guard PublicKeyFingerprint.isValid(peer.fingerprint) else {
            throw TrustedPeerStoreError.invalidFingerprint
        }
        try await loadIfNeeded()
        // Upsert by stable fingerprint first, then by peer ID as a fallback.
        if let idx = peers.firstIndex(where: { $0.fingerprint == peer.fingerprint }) {
            var updated = peer
            updated.isRevoked = false
            updated.trustedAt = Date()
            updated.lastSeenAt = Date()
            peers[idx] = updated
        } else if let idx = peers.firstIndex(where: { $0.id == peer.id }) {
            var updated = peer
            updated.isRevoked = false
            updated.trustedAt = Date()
            updated.lastSeenAt = Date()
            peers[idx] = updated
        } else {
            var trustedPeer = peer
            trustedPeer.lastSeenAt = Date()
            peers.append(trustedPeer)
        }
        try persist()
    }

    public func revokePeer(id: UUID) async throws {
        try await loadIfNeeded()
        guard let idx = peers.firstIndex(where: { $0.id == id }) else { return }
        peers[idx].isRevoked = true
        try persist()
    }

    // MARK: - Extended API

    /// All peers including revoked (for UI display).
    public func allPeers() async throws -> [TrustedPeer] {
        try await loadIfNeeded()
        return peers
    }

    /// Check whether a peer ID is trusted (not revoked).
    public func isTrusted(peerID: UUID) async throws -> Bool {
        try await loadIfNeeded()
        return peers.contains { $0.id == peerID && !$0.isRevoked }
    }

    /// Check whether a fingerprint matches a trusted peer.
    /// This is the hook for certificate pinning verification.
    public func isTrustedFingerprint(_ fingerprint: String) async throws -> Bool {
        try await loadIfNeeded()
        return peers.contains { $0.fingerprint == fingerprint && !$0.isRevoked }
    }

    /// Update the lastSeenAt timestamp for a peer.
    public func updateLastSeen(peerID: UUID) async throws {
        try await loadIfNeeded()
        guard let idx = peers.firstIndex(where: { $0.id == peerID }) else { return }
        peers[idx].lastSeenAt = Date()
        try persist()
    }

    public func updateLastSeen(fingerprint: String) async throws {
        try await loadIfNeeded()
        guard let idx = peers.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        peers[idx].lastSeenAt = Date()
        try persist()
    }

    /// Permanently remove a peer (forget, not just revoke).
    public func removePeer(id: UUID) async throws {
        try await loadIfNeeded()
        peers.removeAll { $0.id == id }
        try persist()
    }

    /// Remove all peers.
    public func removeAll() throws {
        peers.removeAll()
        loaded = true
        try persist()
    }

    /// Synchronous snapshot of whether any non-revoked trusted peer exists, read straight
    /// from disk without hopping through the actor. Used at launch to settle the legacy
    /// plaintext-token policy BEFORE the signaling listener starts, closing the window
    /// where a fast offer raced the async settle.
    public nonisolated func hasAnyTrustedPeerOnDisk() -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let stored = try? Self.decodePeers(from: data) else {
            return false
        }
        return stored.contains { !$0.isRevoked }
    }

    // MARK: - Persistence

    private func loadIfNeeded() async throws {
        guard !loaded else { return }
        let task: Task<Data?, Error>
        if let existing = activeLoadTask {
            task = existing
        } else {
            let url = fileURL
            let log = logger
            // Retry transient read failures before giving up. A paired Mac is most often
            // reached remotely (Tailscale) while it sits at the lock screen, and a file
            // written by an older build with `.completeFileProtection` can be momentarily
            // unreadable there — a single failed read would wrongly re-prompt an already
            // trusted device. New writes use plain atomic write (see persist), so this
            // only bridges legacy files until the next successful write migrates them.
            let created = Task<Data?, Error> {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    return nil
                }
                return try await Self.readWithRetry(url, attempts: 3, logger: log)
            }
            activeLoadTask = created
            task = created
        }

        let data: Data?
        do {
            data = try await task.value
        } catch {
            if activeLoadTask == task {
                activeLoadTask = nil
            }
            // Do NOT mark `loaded` or rename the file — that would erase every
            // pairing. Surface the error so the caller falls back to
            // requires-approval for this single offer, and try again on the next.
            logger.error("Trusted peer store read failed after retries: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        if activeLoadTask == task {
            activeLoadTask = nil
        }
        guard !loaded else { return }
        guard let data else {
            loaded = true
            return
        }
        do {
            peers = try Self.decodePeers(from: data)
            loaded = true
            // Files written by older builds are 0644; tighten without waiting for the next write.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            logger.error("Trusted peer store decode failed; moving aside: \(error.localizedDescription, privacy: .public)")
            let corruptURL = fileURL.deletingPathExtension().appendingPathExtension("corrupt.json")
            try? FileManager.default.moveItem(at: fileURL, to: corruptURL)
            peers = []
            loaded = true
        }
    }

    /// Decodes trusted peers using the default Apple-epoch date strategy first, falling back
    /// to ISO-8601 (with or without fractional seconds) for legacy files before treating the
    /// store as corrupt.
    private static func decodePeers(from data: Data) throws -> [TrustedPeer] {
        do {
            return try JSONDecoder().decode([TrustedPeer].self, from: data)
        } catch let defaultError {
            let isoDecoder = JSONDecoder()
            isoDecoder.dateDecodingStrategy = .iso8601
            if let decoded = try? isoDecoder.decode([TrustedPeer].self, from: data) {
                return decoded
            }
            let fractionalDecoder = JSONDecoder()
            fractionalDecoder.dateDecodingStrategy = .custom { decoder in
                let container = try decoder.singleValueContainer()
                let string = try container.decode(String.self)
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: string) {
                    return date
                }
                formatter.formatOptions = [.withInternetDateTime]
                if let date = formatter.date(from: string) {
                    return date
                }
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date string: \(string)"
                )
            }
            if let decoded = try? fractionalDecoder.decode([TrustedPeer].self, from: data) {
                return decoded
            }
            throw defaultError
        }
    }

    /// Read a file, retrying a few times on transient failures (e.g. a legacy
    /// data-protected file briefly unreadable at the lock screen). Fixed 3 attempts
    /// with a non-blocking async sleep so the cooperative thread pool is never stalled.
    private static func readWithRetry(_ url: URL, attempts: Int, logger: Logger) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<max(1, attempts) {
            do {
                return try Data(contentsOf: url)
            } catch {
                lastError = error
                if attempt < attempts - 1 {
                    logger.error("Trusted peer store read attempt \(attempt + 1) failed (will retry): \(error.localizedDescription, privacy: .public)")
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
        }
        throw lastError ?? CocoaError(.fileReadUnknown)
    }

    private func persist() throws {
        let dir = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } else if dir.lastPathComponent == "RemoteDesktopTool" {
            // The folder also holds the device identity keys. Older builds left it 0755.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        let data = try JSONEncoder().encode(peers)
        // Use `...UntilFirstUserAuthentication`, NOT `.completeFileProtection`. On Apple
        // Silicon macOS with FileVault, data protection can be enforced; `.completeFileProtection`
        // makes the file readable ONLY while the screen is unlocked, so a Mac reached remotely
        // (e.g. over Tailscale) at its lock screen treats every paired device as new and
        // re-prompts. `...UntilFirstUserAuthentication` keeps it encrypted at rest but readable
        // after the first post-boot unlock — i.e. whenever the host app is actually running.
        // Plain atomic write — NO per-file data protection. ponytail: the contents are public-key
        // fingerprints (not secrets — private keys live in the Keychain), and FileVault already
        // encrypts the volume at rest. The data-protection class made this file unreadable at the
        // lock screen on Apple-Silicon + FileVault, so a paired Mac reached remotely over Tailscale
        // while locked re-prompted every already-trusted device. A plain write stays readable
        // whenever the host process is running (i.e. logged in) — exactly when trust is checked.
        // Writing here also migrates any legacy data-protected file to the readable format.
        try data.write(to: fileURL, options: [.atomic])
        // This file decides who is trusted without a prompt, so keep it owner-only.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private static var defaultDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("RemoteDesktopTool", isDirectory: true)
    }
}

private enum TrustedPeerStoreError: Error, LocalizedError {
    case invalidFingerprint
    var errorDescription: String? { "Peer fingerprint must be a 64-character lowercase hex string." }
}
