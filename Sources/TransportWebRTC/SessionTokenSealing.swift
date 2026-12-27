import CryptoKit
import Foundation
import Security
import SharedProtocol
import os

/// ECIES-style sealing for the session token carried inside the signaling offer.
///
/// The offer's session token authenticates the control channel and keys the
/// TLS-PSK data channel, but the offer crosses the plaintext signaling port
/// (9471) for legacy clients. A passive observer on that path could read the
/// token. When the client knows the host's public key, it seals the token to
/// that key instead, so only the host's identity key can recover it.
///
/// The host's identity is a P-256 *signing* key. To keep a single key pair,
/// we deterministically derive a sibling key-agreement key from the signing
/// private scalar via HKDF and advertise its public half alongside the
/// fingerprint. Possession of the identity key is what matters: an attacker
/// who steals the identity private key has already won.
public enum SessionTokenSealing {
    public static let version: UInt8 = 1
    /// Info string binds the derivation to this specific use, so the derived
    /// key can never be confused with another key derived from the same IKM.
    private static let derivationInfo = Data("vamp-session-token-sealing-v1".utf8)
    private static let hkdfSalt = Data("vamp-hkdf-salt-v1".utf8)
    private static let nonceSize = 12
    private static let p256FieldSize = 32
    private static let ephemeralPublicKeySize = 65 // uncompressed x963 P-256
    private static let tagSize = 16

    /// Derive the sibling key-agreement private key from the identity signing
    /// key. Deterministic, so the same identity always produces the same KEM
    /// key (and thus the same advertised public half).
    public static func deriveKeyAgreementKey(
        from signingKey: P256.Signing.PrivateKey
    ) -> P256.KeyAgreement.PrivateKey {
        let ikm = signingKey.x963Representation
        // Rejection-sample HKDF output onto the curve. P-256's order n is very
        // close to 2^256, so this almost never needs more than one attempt;
        // the info counter keeps each attempt distinct.
        for attempt in 0...8 {
            let derived = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: ikm),
                salt: hkdfSalt,
                info: derivationInfo + Data("attempt-\(attempt)".utf8),
                outputByteCount: p256FieldSize
            )
            let raw = derived.withUnsafeBytes { Data($0) }
            if let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) {
                return key
            }
        }
        // Unreachable in practice: 256 bits of CSPRNG output falls under the
        // curve order (2^256 − ~2^224) with overwhelming probability, and nine
        // attempts cover any pathological corner. A fallback that fatally
        // fails is better than silently weakening the key.
        fatalError("Unable to derive a valid P-256 key-agreement key")
    }

    /// Seal `plaintext` to `recipient`. Output layout:
    /// `[1 byte version][65-byte ephemeral P-256 x963 public key][12-byte
    /// nonce][ciphertext][16-byte tag]`.
    public static func seal(_ plaintext: Data, to recipient: P256.KeyAgreement.PublicKey) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient)
        let symmetricKey = deriveAESKey(from: shared)
        let box = try AES.GCM.seal(plaintext, using: symmetricKey) // random nonce
        let nonceBytes = box.nonce.withUnsafeBytes { Data($0) }
        var output = Data([version])
        output.append(ephemeral.publicKey.x963Representation)
        output.append(nonceBytes)
        output.append(box.ciphertext)
        output.append(box.tag)
        return output
    }

    /// Open a blob produced by `seal(_:to:)` with the recipient's derived key.
    public static func open(_ sealed: Data, with key: P256.KeyAgreement.PrivateKey) -> Data? {
        let minimumLength = 1 + ephemeralPublicKeySize + nonceSize + tagSize
        let base = sealed.startIndex
        guard sealed.count >= minimumLength, sealed[base] == version else { return nil }
        var offset = base + 1
        guard let ephemeralPub = try? P256.KeyAgreement.PublicKey(
            x963Representation: sealed[offset..<(offset + ephemeralPublicKeySize)]
        ) else { return nil }
        offset += ephemeralPublicKeySize
        guard let nonce = try? AES.GCM.Nonce(data: sealed[offset..<(offset + nonceSize)]) else { return nil }
        offset += nonceSize
        let tagStart = sealed.endIndex - tagSize
        let ciphertext = sealed[offset..<tagStart]
        let tag = sealed[tagStart..<sealed.endIndex]
        guard let shared = try? key.sharedSecretFromKeyAgreement(with: ephemeralPub) else { return nil }
        let symmetricKey = deriveAESKey(from: shared)
        guard let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag) else {
            return nil
        }
        return try? AES.GCM.open(box, using: symmetricKey)
    }

    // MARK: - Signed host key bundle

    /// Domain separator: a bundle signature can never be mistaken for a
    /// signaling-envelope signature (those sign JSON) or any other use of the
    /// identity key.
    private static let bundleDomain = Data("vamp-host-key-bundle-v1".utf8)
    /// Bounds on the client-chosen nonce the host is willing to sign.
    public static let keyBundleNonceLengths = 16...64

    /// SHA-256 hex of an x963 signing public key — the same value
    /// `CryptoIdentityService.fingerprint` reports and clients pin.
    public static func fingerprint(ofSigningPublicKey key: Data) -> String {
        SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
    }

    /// Every field is length-prefixed, so no two different field splits can
    /// produce the same signed bytes.
    private static func bundleTranscript(signingPublicKey: Data, keyAgreementPublicKey: Data, nonce: Data) -> Data {
        var transcript = bundleDomain
        for field in [nonce, signingPublicKey, keyAgreementPublicKey] {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { transcript.append(contentsOf: $0) }
            transcript.append(field)
        }
        return transcript
    }

    /// Host side: bind this identity's key-agreement key to its signing key.
    /// Returns nil for a nonce outside `keyBundleNonceLengths`.
    public static func makeKeyBundle(signingKey: P256.Signing.PrivateKey, nonce: Data) -> SignedHostKeyBundle? {
        guard keyBundleNonceLengths.contains(nonce.count) else { return nil }
        let signingPublicKey = Data(signingKey.publicKey.x963Representation)
        let keyAgreementPublicKey = Data(deriveKeyAgreementKey(from: signingKey).publicKey.x963Representation)
        guard let signature = try? signingKey.signature(for: bundleTranscript(
            signingPublicKey: signingPublicKey,
            keyAgreementPublicKey: keyAgreementPublicKey,
            nonce: nonce
        )) else { return nil }
        return SignedHostKeyBundle(
            signingPublicKey: signingPublicKey,
            keyAgreementPublicKey: keyAgreementPublicKey,
            nonce: nonce,
            signature: signature.derRepresentation
        )
    }

    /// Client side: accept a bundle only if it answers `nonce` and its
    /// signature verifies under the signing key it carries. The caller must
    /// still compare the returned fingerprint with the one it trusts — a valid
    /// bundle proves key ownership, not that the owner is the right Mac.
    public static func verifyKeyBundle(
        _ bundle: SignedHostKeyBundle,
        nonce: Data
    ) -> (keyAgreementKey: P256.KeyAgreement.PublicKey, fingerprint: String)? {
        guard keyBundleNonceLengths.contains(nonce.count), bundle.nonce == nonce,
              let signingKey = try? P256.Signing.PublicKey(x963Representation: bundle.signingPublicKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: bundle.signature),
              signingKey.isValidSignature(signature, for: bundleTranscript(
                  signingPublicKey: bundle.signingPublicKey,
                  keyAgreementPublicKey: bundle.keyAgreementPublicKey,
                  nonce: nonce
              )),
              let keyAgreementKey = try? P256.KeyAgreement.PublicKey(x963Representation: bundle.keyAgreementPublicKey)
        else { return nil }
        return (keyAgreementKey, fingerprint(ofSigningPublicKey: bundle.signingPublicKey))
    }

    // MARK: - Legacy Plaintext Token Telemetry

    /// Thread-safe snapshot of how many times legacy unsealed plaintext session
    /// token fallback has been exercised in this process.
    public struct LegacyPlaintextTokenTelemetry: Sendable, Equatable {
        public let fallbackCount: UInt64
        public let lastFallbackAt: Date?

        public init(fallbackCount: UInt64, lastFallbackAt: Date?) {
            self.fallbackCount = fallbackCount
            self.lastFallbackAt = lastFallbackAt
        }
    }

    private struct LegacyTelemetryState: Sendable {
        var fallbackCount: UInt64 = 0
        var lastFallbackAt: Date?
    }

    private static let legacyTelemetryLock = OSAllocatedUnfairLock(initialState: LegacyTelemetryState())
    private static let logger = Logger(subsystem: "com.remotedesktop.transport", category: "SessionTokenSealing")

    /// Records a legacy plaintext session token fallback hit, emits a warning log
    /// (without ever logging token bytes), and returns the updated monotonic count.
    @discardableResult
    public static func recordLegacyPlaintextTokenFallback(peerDescription: String? = nil) -> UInt64 {
        let count = legacyTelemetryLock.withLock { state -> UInt64 in
            state.fallbackCount &+= 1
            state.lastFallbackAt = Date()
            return state.fallbackCount
        }
        let peer = peerDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (peer?.isEmpty == false) ? peer! : "unknown-peer"
        logger.warning("Legacy plaintext session token fallback used (count=\(count), peer=\(label, privacy: .public)); update client to signed key exchange")
        return count
    }

    public static var legacyPlaintextTokenTelemetry: LegacyPlaintextTokenTelemetry {
        legacyTelemetryLock.withLock {
            LegacyPlaintextTokenTelemetry(
                fallbackCount: $0.fallbackCount,
                lastFallbackAt: $0.lastFallbackAt
            )
        }
    }

    public static func resetLegacyPlaintextTokenTelemetry() {
        legacyTelemetryLock.withLock {
            $0 = LegacyTelemetryState()
        }
    }

    private static func deriveAESKey(from shared: SharedSecret) -> SymmetricKey {
        let sharedBytes = shared.withUnsafeBytes { Data($0) }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedBytes),
            salt: hkdfSalt,
            info: derivationInfo,
            outputByteCount: p256FieldSize
        )
    }
}
