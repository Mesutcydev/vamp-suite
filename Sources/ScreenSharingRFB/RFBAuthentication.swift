import CommonCrypto
import CryptoKit
import Foundation
import Security

/// RFB security types relevant to macOS Screen Sharing and standard VNC servers.
public enum RFBSecurityType: UInt8, Sendable, Equatable {
    case invalid = 0
    case none = 1
    case vncAuth = 2
    /// Apple Remote Desktop / macOS Screen Sharing Diffie-Hellman (Mac username + password).
    case appleARD = 30
    /// Apple proprietary RFB 3.889 security types (for informative error messages).
    case appleDH = 33
    case appleSRP = 35
    case appleKerberos = 36
}

public enum RFBAuthMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Authenticate with a macOS user account (username + password) via ARD Security Type 30.
    case macAccount
    /// Authenticate with a VNC password (8-character DES challenge) via Security Type 2.
    case vncPassword
    /// No authentication (Security Type 1), e.g., localhost over an SSH tunnel.
    case none

    public var id: String { rawValue }
}

public struct RFBCredentials: Sendable, Equatable {
    public var authMode: RFBAuthMode
    public var username: String
    public var password: String

    public init(authMode: RFBAuthMode = .macAccount, username: String = "", password: String = "") {
        self.authMode = authMode
        self.username = username
        self.password = password
    }
}

public enum RFBAuthError: LocalizedError, Equatable, Sendable {
    case noSupportedSecurityType(offered: [UInt8])
    case usernameRequiredForMacAuth
    case vncPasswordNotEnabledOnMac
    case passwordRequired
    case malformedARDParameters
    case cryptoFailure(Int32)
    case randomGenerationFailed
    case authenticationRejected(String?)

    private static func securityTypeLabel(_ raw: UInt8) -> String {
        switch raw {
        case 1: return "None"
        case 2: return "VNC Password"
        case 16: return "Tight"
        case 18: return "TLS"
        case 19: return "VeNCrypt"
        case 30: return "Apple ARD"
        case 33: return "Apple DH"
        case 35: return "Apple SRP"
        case 36: return "Kerberos"
        default: return "Type \(raw)"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .noSupportedSecurityType(let offered):
            let list = offered.map(Self.securityTypeLabel).joined(separator: ", ")
            return "This Mac offered unsupported Screen Sharing authentication (\(list)). Enable Screen Sharing in System Settings → General → Sharing."
        case .usernameRequiredForMacAuth:
            return "Enter your Mac’s short account username and login password to sign in to Screen Sharing."
        case .vncPasswordNotEnabledOnMac:
            return "This Mac does not have VNC Password enabled. Switch to Mac Account sign-in, or enable “VNC viewers may control screen with password” in macOS Screen Sharing → ⓘ."
        case .passwordRequired:
            return "Enter a password to sign in to Screen Sharing."
        case .malformedARDParameters:
            return "Received invalid Diffie-Hellman parameters from the Mac."
        case .cryptoFailure(let status):
            return "Authentication encryption failed (code \(status))."
        case .randomGenerationFailed:
            return "Could not generate secure random bytes for authentication."
        case .authenticationRejected(let reason):
            if let reason, !reason.isEmpty {
                return "Sign-in failed: \(reason)"
            }
            return "Sign-in failed. Check your Mac short username and login password (or VNC password) and try again."
        }
    }
}

/// Pure cryptographic helpers for RFB authentication:
/// - Type 30 (Apple ARD Diffie-Hellman + MD5 + AES-128-ECB)
/// - Type 2 (Standard VNC DES with bit-reversed key bytes)
public enum RFBAuthentication {
    public struct ARDServerParameters: Sendable, Equatable {
        public let generator: UInt16
        public let keyLength: Int
        public let prime: Data
        public let serverPublicKey: Data

        public init(generator: UInt16, keyLength: Int, prime: Data, serverPublicKey: Data) {
            self.generator = generator
            self.keyLength = keyLength
            self.prime = prime
            self.serverPublicKey = serverPublicKey
        }
    }

    public struct ARDClientResponse: Sendable, Equatable {
        /// 128-byte AES-128-ECB encrypted `[username\0...][password\0...]` block.
        public let encryptedCredentials: Data
        /// `keyLength`-byte big-endian client Diffie-Hellman public key.
        public let clientPublicKey: Data

        /// Wire payload sent to `screensharingd`: ciphertext (128 bytes) followed by public key (`keyLength` bytes).
        public var wirePayload: Data {
            var data = Data(capacity: encryptedCredentials.count + clientPublicKey.count)
            data.append(encryptedCredentials)
            data.append(clientPublicKey)
            return data
        }
    }

    /// Selects the best supported security type from the server's offered list given user credentials.
    public static func selectSecurityType(
        offered: [UInt8],
        credentials: RFBCredentials
    ) throws -> RFBSecurityType {
        let hasARD = offered.contains(RFBSecurityType.appleARD.rawValue)
        let hasVNC = offered.contains(RFBSecurityType.vncAuth.rawValue)
        let hasNone = offered.contains(RFBSecurityType.none.rawValue)

        switch credentials.authMode {
        case .macAccount:
            if hasARD {
                if credentials.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw RFBAuthError.usernameRequiredForMacAuth
                }
                return .appleARD
            }
            if hasVNC {
                guard !credentials.password.isEmpty else { throw RFBAuthError.passwordRequired }
                return .vncAuth
            }
            if hasNone { return .none }

        case .vncPassword:
            if hasVNC {
                guard !credentials.password.isEmpty else { throw RFBAuthError.passwordRequired }
                return .vncAuth
            }
            if hasARD {
                throw RFBAuthError.vncPasswordNotEnabledOnMac
            }
            if hasNone { return .none }

        case .none:
            if hasNone { return .none }
            if hasARD { throw RFBAuthError.usernameRequiredForMacAuth }
            if hasVNC { throw RFBAuthError.passwordRequired }
        }

        throw RFBAuthError.noSupportedSecurityType(offered: offered)
    }

    /// Computes the Apple ARD (Security Type 30) client response.
    /// Supplying `privateKeyOverride` and `paddingOverride` enables deterministic unit testing.
    public static func makeARDResponse(
        parameters: ARDServerParameters,
        username: String,
        password: String,
        privateKeyOverride: Data? = nil,
        paddingOverride: Data? = nil
    ) throws -> ARDClientResponse {
        let keyLength = parameters.keyLength
        guard (64...1024).contains(keyLength),
              parameters.prime.count == keyLength,
              parameters.serverPublicKey.count == keyLength,
              parameters.generator >= 2 else {
            throw RFBAuthError.malformedARDParameters
        }

        let privateKeyBytes: Data
        if let override = privateKeyOverride {
            privateKeyBytes = override
        } else {
            // Modern macOS screensharingd uses 4096-bit (512-byte) DH primes.
            // Per RFC 3526 §8 / NIST SP 800-56A, a 256-bit (32-byte) ephemeral
            // exponent provides full 128-bit security (matching AES-128) while
            // running ~16x faster than a 4096-bit exponent.
            var randomPriv = Array(try secureRandomBytes(count: min(keyLength, 32)))
            randomPriv[0] |= 0x80 // ensure full 256-bit magnitude
            privateKeyBytes = Data(randomPriv)
        }

        let g = RFBBigUInt(UInt64(parameters.generator))
        let p = RFBBigUInt(bigEndianBytes: parameters.prime)
        let serverPub = RFBBigUInt(bigEndianBytes: parameters.serverPublicKey)
        let priv = RFBBigUInt(bigEndianBytes: privateKeyBytes)

        guard !p.isZero, !priv.isZero else {
            throw RFBAuthError.malformedARDParameters
        }

        let clientPub = g.modPow(exponent: priv, modulus: p).toBigEndianBytes(paddedTo: keyLength)
        var sharedSecret = serverPub.modPow(exponent: priv, modulus: p).toBigEndianBytes(paddedTo: keyLength)

        // Apple ARD derives the 128-bit AES key as MD5(sharedSecret).
        var aesKey = Data(Insecure.MD5.hash(data: sharedSecret))

        // 128-byte credential block: [0..63] username + NUL + random pad, [64..127] password + NUL + random pad.
        var plaintext: [UInt8]
        if let paddingOverride, paddingOverride.count == 128 {
            plaintext = Array(paddingOverride)
        } else {
            plaintext = Array(try secureRandomBytes(count: 128))
        }
        defer {
            zeroize(&plaintext)
            zeroizeData(&sharedSecret)
            zeroizeData(&aesKey)
        }

        let userBytes = Array(username.utf8.prefix(63))
        for i in 0..<userBytes.count {
            plaintext[i] = userBytes[i]
        }
        plaintext[userBytes.count] = 0

        let passBytes = Array(password.utf8.prefix(63))
        for i in 0..<passBytes.count {
            plaintext[64 + i] = passBytes[i]
        }
        plaintext[64 + passBytes.count] = 0

        let ciphertext = try aes128ECBEncrypt(plaintext: Data(plaintext), key: aesKey)
        return ARDClientResponse(encryptedCredentials: ciphertext, clientPublicKey: clientPub)
    }

    /// Computes the standard VNC Authentication (Security Type 2) 16-byte DES-ECB challenge response.
    public static func makeVNCAuthResponse(challenge: Data, password: String) throws -> Data {
        guard challenge.count == 16 else {
            throw RFBAuthError.cryptoFailure(Int32(kCCParamError))
        }

        // Standard VNC takes up to 8 bytes of password, zero-padded, with each byte's bits reversed.
        var rawKey = [UInt8](repeating: 0, count: 8)
        defer { zeroize(&rawKey) }
        let passwordBytes = Array(password.utf8.prefix(8))
        for i in 0..<passwordBytes.count {
            rawKey[i] = reverseBits(passwordBytes[i])
        }

        var output = [UInt8](repeating: 0, count: 16)
        var bytesWritten = 0
        let status = challenge.withUnsafeBytes { challengePtr in
            CCCrypt(
                CCOperation(kCCEncrypt),
                CCAlgorithm(kCCAlgorithmDES),
                CCOptions(kCCOptionECBMode),
                rawKey,
                kCCKeySizeDES,
                nil,
                challengePtr.baseAddress,
                16,
                &output,
                output.count,
                &bytesWritten
            )
        }
        guard status == kCCSuccess, bytesWritten == 16 else {
            throw RFBAuthError.cryptoFailure(status)
        }
        return Data(output)
    }

    public static func reverseBits(_ byte: UInt8) -> UInt8 {
        var b = byte
        b = ((b & 0xF0) >> 4) | ((b & 0x0F) << 4)
        b = ((b & 0xCC) >> 2) | ((b & 0x33) << 2)
        b = ((b & 0xAA) >> 1) | ((b & 0x55) << 1)
        return b
    }

    private static func aes128ECBEncrypt(plaintext: Data, key: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, plaintext.count % kCCBlockSizeAES128 == 0 else {
            throw RFBAuthError.cryptoFailure(Int32(kCCParamError))
        }
        var output = [UInt8](repeating: 0, count: plaintext.count)
        var bytesWritten = 0
        let status = key.withUnsafeBytes { keyPtr in
            plaintext.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    inPtr.baseAddress,
                    plaintext.count,
                    &output,
                    output.count,
                    &bytesWritten
                )
            }
        }
        guard status == kCCSuccess, bytesWritten == plaintext.count else {
            throw RFBAuthError.cryptoFailure(status)
        }
        return Data(output)
    }

    private static func secureRandomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw RFBAuthError.randomGenerationFailed
        }
        return Data(bytes)
    }

    private static func zeroize(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                memset_s(base, raw.count, 0, raw.count)
            }
        }
    }

    private static func zeroizeData(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                memset_s(base, raw.count, 0, raw.count)
            }
        }
    }
}
