import CryptoKit
import Foundation

#if canImport(Curve25519)
#endif

/// Noise_IK_25519_ChaChaPoly_SHA256 handshake (Noise Protocol Framework rev. 34).
///
/// IK is a one-way-authenticated pattern: the initiator already knows the responder's
/// static X25519 public key (for Vamp: obtained from the host's signed key bundle),
/// and the responder learns/verifies the initiator's static key inside the first
/// encrypted message. Both sides end with the same two directional transport keys
/// plus a handshake hash suitable for channel binding.
///
/// Wire format: message1 = `-> e, es, s, ss` (+ encrypted payload)
///              message2 = `<- e, ee, se`     (+ encrypted payload)
public enum NoiseIKHandshake {
    public static let protocolName = "Noise_IK_25519_ChaChaPoly_SHA256"

    public enum Error: Swift.Error, Equatable, LocalizedError {
        case invalidKey
        case malformedMessage
        case authenticationFailed
        case unexpectedInitiatorStaticKey
        case invalidPayloadLength

        public var errorDescription: String? {
            switch self {
            case .invalidKey: return "Invalid Noise key material."
            case .malformedMessage: return "Malformed Noise handshake message."
            case .authenticationFailed: return "Noise handshake authentication failed."
            case .unexpectedInitiatorStaticKey: return "Noise initiator static key did not match the trusted key."
            case .invalidPayloadLength: return "Noise handshake payload is too large."
            }
        }
    }

    /// Static or ephemeral X25519 key pair.
    public struct KeyPair: Sendable {
        public let privateKey: Curve25519.KeyAgreement.PrivateKey

        public init() {
            self.privateKey = Curve25519.KeyAgreement.PrivateKey()
        }

        public init(rawRepresentation: Data) throws {
            do {
                self.privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawRepresentation)
            } catch {
                throw Error.invalidKey
            }
        }

        public var publicKeyData: Data {
            privateKey.publicKey.rawRepresentation
        }
    }

    /// Directional transport keys plus the final handshake hash.
    public struct SessionKeys: Sendable, Equatable {
        /// Initiator → responder AEAD key (32 bytes).
        public let initiatorToResponder: Data
        /// Responder → initiator AEAD key (32 bytes).
        public let responderToInitiator: Data
        /// Final handshake hash, usable as a channel binding.
        public let handshakeHash: Data
    }

    public struct Message1: Sendable {
        public let bytes: Data
        /// Ephemeral X25519 public key (first 32 bytes of message 1).
        public var ephemeralPublicKey: Data { Data(bytes.prefix(32)) }
    }

    public struct Message2: Sendable {
        public let bytes: Data
        public var ephemeralPublicKey: Data { Data(bytes.prefix(32)) }
    }

    // MARK: - Initiator

    /// Initiator step 1: `-> e, es, s, ss` (+ payload).
    /// - Parameters:
    ///   - localStatic: initiator static key pair.
    ///   - remoteStaticPublicKey: responder's static public key (32 bytes), trusted out of band.
    ///   - payload: optional application payload carried encrypted in message 1.
    public static func initiate(
        localStatic: KeyPair,
        remoteStaticPublicKey: Data,
        payload: Data = Data()
    ) throws -> (message: Message1, state: InitiatingState) {
        guard remoteStaticPublicKey.count == 32 else { throw Error.invalidKey }
        let remoteStatic: Curve25519.KeyAgreement.PublicKey
        do {
            remoteStatic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteStaticPublicKey)
        } catch {
            throw Error.invalidKey
        }

        var symmetric = SymmetricState()
        let ephemeral = KeyPair()
        symmetric.mixHash(ephemeral.publicKeyData)
        try symmetric.mixKey(dh(ephemeral.privateKey, remoteStatic))
        let encryptedStatic = try symmetric.encryptAndHash(localStatic.publicKeyData)
        try symmetric.mixKey(dh(localStatic.privateKey, remoteStatic))
        let encryptedPayload = try symmetric.encryptAndHash(payload)

        var bytes = Data()
        bytes.append(ephemeral.publicKeyData)
        bytes.append(encryptedStatic)
        bytes.append(encryptedPayload)
        return (Message1(bytes: bytes), InitiatingState(symmetric: symmetric, ephemeral: ephemeral, localStatic: localStatic))
    }

    public struct InitiatingState: Sendable {
        fileprivate var symmetric: SymmetricState
        public let ephemeral: KeyPair
        public let localStatic: KeyPair

        /// Initiator step 2: consume `<- e, ee, se` (+ payload) and derive transport keys.
        public mutating func finish(
            response: Message2
        ) throws -> (payload: Data, keys: SessionKeys) {
            let bytes = response.bytes
            // e(32) + encrypted payload (>= 16)
            guard bytes.count >= 32 + 16 else { throw Error.malformedMessage }
            let remoteEphemeral = try publicKey(from: Data(bytes.prefix(32)))
            let ciphertext = Data(bytes.dropFirst(32))
            symmetric.mixHash(remoteEphemeral.rawRepresentation)
            try symmetric.mixKey(dh(ephemeral.privateKey, remoteEphemeral))
            try symmetric.mixKey(dh(localStatic.privateKey, remoteEphemeral))
            let payload = try symmetric.decryptAndHash(ciphertext)
            let keys = symmetric.split()
            return (payload, keys)
        }
    }

    // MARK: - Responder

    /// Responder step 1: consume `-> e, es, s, ss` and verify the initiator static key.
    public static func respond(
        localStatic: KeyPair,
        expectedInitiatorStaticPublicKey: Data,
        message: Message1,
        payload: Data = Data()
    ) throws -> (message: Message2, payload: Data, state: RespondingState) {
        guard expectedInitiatorStaticPublicKey.count == 32 else { throw Error.invalidKey }
        let bytes = message.bytes
        // e(32) + encrypted static(48) + encrypted payload(>=16)
        guard bytes.count >= 32 + 48 + 16 else { throw Error.malformedMessage }
        let remoteEphemeral = try publicKey(from: Data(bytes.prefix(32)))
        let encryptedStatic = Data(bytes.dropFirst(32).prefix(48))
        let encryptedPayload = Data(bytes.dropFirst(80))

        var symmetric = SymmetricState()
        symmetric.mixHash(remoteEphemeral.rawRepresentation)
        try symmetric.mixKey(dh(localStatic.privateKey, remoteEphemeral))
        let initiatorStaticData = try symmetric.decryptAndHash(encryptedStatic)
        guard initiatorStaticData.count == 32 else { throw Error.invalidKey }
        guard constantTimeEqual(initiatorStaticData, expectedInitiatorStaticPublicKey) else {
            throw Error.unexpectedInitiatorStaticKey
        }
        let initiatorStatic = try publicKey(from: initiatorStaticData)
        try symmetric.mixKey(dh(localStatic.privateKey, initiatorStatic))
        let payload1 = try symmetric.decryptAndHash(encryptedPayload)

        // Response: <- e, ee, se (+ payload)
        let ephemeral = KeyPair()
        symmetric.mixHash(ephemeral.publicKeyData)
        try symmetric.mixKey(dh(ephemeral.privateKey, remoteEphemeral))
        try symmetric.mixKey(dh(ephemeral.privateKey, initiatorStatic))
        let encryptedResponsePayload = try symmetric.encryptAndHash(payload)
        var out = Data()
        out.append(ephemeral.publicKeyData)
        out.append(encryptedResponsePayload)
        return (Message2(bytes: out), payload1, RespondingState(symmetric: symmetric))
    }

    public struct RespondingState: Sendable {
        fileprivate var symmetric: SymmetricState

        /// Responder step 2: derive transport keys.
        public func finish() -> SessionKeys {
            symmetric.split()
        }
    }

    // MARK: - Symmetric state

    fileprivate struct SymmetricState {
        var h: Data
        var ck: Data
        var k: Data?
        var nonce: UInt64 = 0

        init() {
            let name = Data(protocolName.utf8)
            // Noise protocol names are padded with zero bytes to HASHLEN (32).
            var padded = name
            if padded.count < 32 { padded.append(Data(count: 32 - padded.count)) }
            self.h = padded.count == 32 ? padded : Self.hash(padded)
            self.ck = self.h
            self.k = nil
        }

        private static func hash(_ data: Data) -> Data {
            Data(SHA256.hash(data: data))
        }

        mutating func mixHash(_ data: Data) {
            h = Self.hash(h + data)
        }

        mutating func mixKey(_ inputKeyMaterial: Data) {
            let derived = Self.hkdf(salt: ck, inputKeyMaterial: inputKeyMaterial, count: 64)
            ck = Data(derived.prefix(32))
            k = Data(derived.suffix(32))
            nonce = 0
        }

        mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
            guard plaintext.count <= Self.maxPayloadBytes else { throw Error.invalidPayloadLength }
            let ciphertext: Data
            if let k {
                ciphertext = try Self.aeadSeal(plaintext, key: k, nonce: nonce, ad: h)
                nonce += 1
            } else {
                ciphertext = plaintext
            }
            mixHash(ciphertext)
            return ciphertext
        }

        mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
            let plaintext: Data
            if let k {
                plaintext = try Self.aeadOpen(ciphertext, key: k, nonce: nonce, ad: h)
                nonce += 1
            } else {
                plaintext = ciphertext
            }
            mixHash(ciphertext)
            return plaintext
        }

        func split() -> SessionKeys {
            let derived = Self.hkdf(salt: ck, inputKeyMaterial: Data(), count: 64)
            return SessionKeys(
                initiatorToResponder: Data(derived.prefix(32)),
                responderToInitiator: Data(derived.suffix(32)),
                handshakeHash: h
            )
        }

        static let maxPayloadBytes = 65_535

        static func hkdf(salt: Data, inputKeyMaterial: Data, count: Int) -> Data {
            let key = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: SymmetricKey(data: inputKeyMaterial),
                salt: salt.isEmpty ? Data(count: 32) : salt,
                info: Data(),
                outputByteCount: count
            )
            return key.withUnsafeBytes { Data($0) }
        }

        static func aeadSeal(_ plaintext: Data, key: Data, nonce: UInt64, ad: Data) throws -> Data {
            let box = try ChaChaPoly.seal(
                plaintext,
                using: SymmetricKey(data: key),
                nonce: try Self.nonce(nonce),
                authenticating: ad
            )
            // Noise EncryptWithAd returns ciphertext || tag; the nonce is implicit.
            return box.ciphertext + box.tag
        }

        static func aeadOpen(_ ciphertext: Data, key: Data, nonce: UInt64, ad: Data) throws -> Data {
            guard ciphertext.count >= 16 else { throw Error.malformedMessage }
            do {
                let box = try ChaChaPoly.SealedBox(
                    nonce: try Self.nonce(nonce),
                    ciphertext: Data(ciphertext.prefix(ciphertext.count - 16)),
                    tag: Data(ciphertext.suffix(16))
                )
                return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: ad)
            } catch {
                throw Error.authenticationFailed
            }
        }

        /// Noise nonces are 96-bit ChaChaPoly nonces: 4 zero bytes + 64-bit little-endian counter.
        static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
            var bytes = Data(count: 12)
            var value = counter.littleEndian
            withUnsafeBytes(of: &value) { raw in
                bytes.replaceSubrange(4..<12, with: raw)
            }
            return try ChaChaPoly.Nonce(data: bytes)
        }
    }

    // MARK: - Helpers

    private static func publicKey(from data: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard data.count == 32 else { throw Error.invalidKey }
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
        } catch {
            throw Error.invalidKey
        }
    }

    private static func dh(
        _ privateKey: Curve25519.KeyAgreement.PrivateKey,
        _ publicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> Data {
        do {
            let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
            return shared.withUnsafeBytes { Data($0) }
        } catch {
            throw Error.invalidKey
        }
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= a ^ b }
        return diff == 0
    }
}
