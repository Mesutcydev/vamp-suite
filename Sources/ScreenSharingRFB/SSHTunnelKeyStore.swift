import CryptoKit
import Foundation
import Security

/// Configuration for tunneling Screen Sharing (RFB) over an SSH-2 `direct-tcpip` channel.
public struct SSHTunnelConfiguration: Codable, Hashable, Sendable {
    public var enabled: Bool
    public var sshHost: String
    public var sshPort: UInt16
    public var sshUsername: String
    public var usePublicKeyAuth: Bool
    /// Remote host reached from the SSH server (usually `127.0.0.1` for the same Mac).
    public var remoteTargetHost: String
    /// Remote RFB port reached from the SSH server (usually `5900`).
    public var remoteTargetPort: UInt16

    public init(
        enabled: Bool = false,
        sshHost: String = "",
        sshPort: UInt16 = 22,
        sshUsername: String = "",
        usePublicKeyAuth: Bool = true,
        remoteTargetHost: String = "127.0.0.1",
        remoteTargetPort: UInt16 = 5900
    ) {
        self.enabled = enabled
        self.sshHost = sshHost
        self.sshPort = sshPort
        self.sshUsername = sshUsername
        self.usePublicKeyAuth = usePublicKeyAuth
        self.remoteTargetHost = remoteTargetHost
        self.remoteTargetPort = remoteTargetPort
    }
}

/// Manages Vamp Control's Ed25519 SSH private key in Apple Keychain and OpenSSH host-key pins.
public enum SSHTunnelKeyStore {
    private static let keyService = "com.mesutcy.remotedesktop.ssh.ed25519"
    private static let keyAccount = "default-client-key"
    private static let passwordService = "com.mesutcy.remotedesktop.ssh.password"
    private static let hostPinsDefaultsKey = "com.remotedesktop.ssh.hostPins.v1"

    /// Returns the persistent Ed25519 signing key from Keychain, generating one on first use.
    public static func loadOrCreatePrivateKey() -> Curve25519.Signing.PrivateKey {
        if let existing = loadPrivateKey() {
            return existing
        }
        let fresh = Curve25519.Signing.PrivateKey()
        savePrivateKey(fresh)
        return fresh
    }

    public static func loadPrivateKey() -> Curve25519.Signing.PrivateKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccount as String: keyAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let raw = item as? Data else { return nil }
        return try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    }

    public static func savePrivateKey(_ key: Curve25519.Signing.PrivateKey) {
        let delQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccount as String: keyAccount
        ]
        SecItemDelete(delQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccount as String: keyAccount,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: key.rawRepresentation
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    @discardableResult
    public static func regenerateKey() -> Curve25519.Signing.PrivateKey {
        let fresh = Curve25519.Signing.PrivateKey()
        savePrivateKey(fresh)
        return fresh
    }

    /// Formats the SSH wire-format `ssh-ed25519` public key blob (`string "ssh-ed25519" || string rawPubKey`).
    public static func publicKeyBlob(for publicKey: Curve25519.Signing.PublicKey) -> Data {
        var blob = Data()
        blob.appendSSHString(Data("ssh-ed25519".utf8))
        blob.appendSSHString(publicKey.rawRepresentation)
        return blob
    }

    /// Formats a standard OpenSSH `authorized_keys` line (`ssh-ed25519 AAAA... vamp-control`).
    public static func authorizedKeysLine(
        for key: Curve25519.Signing.PrivateKey = loadOrCreatePrivateKey(),
        comment: String = "vamp-control"
    ) -> String {
        let blob = publicKeyBlob(for: key.publicKey)
        return "ssh-ed25519 \(blob.base64EncodedString()) \(comment)"
    }

    /// Computes OpenSSH-style `SHA256:...` fingerprint for any SSH public key blob.
    public static func sha256Fingerprint(ofKeyBlob blob: Data) -> String {
        let digest = Data(SHA256.hash(data: blob))
        let b64 = digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:\(b64)"
    }

    /// Imports an unencrypted OpenSSH Ed25519 private key (`-----BEGIN OPENSSH PRIVATE KEY-----`).
    public static func importOpenSSHEd25519PrivateKey(_ pem: String) -> Curve25519.Signing.PrivateKey? {
        let lines = pem
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
        guard let decoded = Data(base64Encoded: lines.joined()) else { return nil }
        let magic = Data("openssh-key-v1\0".utf8)
        guard decoded.starts(with: magic) else { return nil }

        var reader = SSHBinaryReader(data: decoded, offset: magic.count)
        guard let cipherName = reader.readUTF8String(),
              let kdfName = reader.readUTF8String(),
              let _ = reader.readStringData(), // kdfOptions
              let numKeys = reader.readUInt32(),
              cipherName == "none", kdfName == "none", numKeys >= 1,
              let _ = reader.readStringData(), // publicKey blob
              let privSection = reader.readStringData() else {
            return nil
        }

        var privReader = SSHBinaryReader(data: privSection)
        guard let check1 = privReader.readUInt32(),
              let check2 = privReader.readUInt32(),
              check1 == check2,
              let keyType = privReader.readUTF8String(),
              keyType == "ssh-ed25519",
              let _ = privReader.readStringData(), // pub (32 bytes)
              let privAndPub = privReader.readStringData(),
              privAndPub.count >= 32 else {
            return nil
        }
        let seed = privAndPub.prefix(32)
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        savePrivateKey(key)
        return key
    }

    // MARK: - SSH Password Storage (Keychain)

    public static func saveSSHPassword(_ password: String, for hostID: UUID) {
        deleteSSHPassword(for: hostID)
        guard !password.isEmpty, let data = password.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passwordService,
            kSecAttrAccount as String: hostID.uuidString,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    public static func loadSSHPassword(for hostID: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passwordService,
            kSecAttrAccount as String: hostID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func deleteSSHPassword(for hostID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: passwordService,
            kSecAttrAccount as String: hostID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - TOFU Host Key Pins

    public static func pinnedFingerprint(host: String, port: UInt16) -> String? {
        let key = "\(host.lowercased()):\(port)"
        let map = UserDefaults.standard.dictionary(forKey: hostPinsDefaultsKey) as? [String: String]
        return map?[key]
    }

    public static func savePinnedFingerprint(_ fingerprint: String, host: String, port: UInt16) {
        let key = "\(host.lowercased()):\(port)"
        var map = (UserDefaults.standard.dictionary(forKey: hostPinsDefaultsKey) as? [String: String]) ?? [:]
        map[key] = fingerprint
        UserDefaults.standard.set(map, forKey: hostPinsDefaultsKey)
    }

    public static func clearPinnedFingerprint(host: String, port: UInt16) {
        let key = "\(host.lowercased()):\(port)"
        var map = (UserDefaults.standard.dictionary(forKey: hostPinsDefaultsKey) as? [String: String]) ?? [:]
        map.removeValue(forKey: key)
        UserDefaults.standard.set(map, forKey: hostPinsDefaultsKey)
    }

    public static func allPinnedFingerprints() -> [(hostPort: String, fingerprint: String)] {
        let map = (UserDefaults.standard.dictionary(forKey: hostPinsDefaultsKey) as? [String: String]) ?? [:]
        return map.sorted { $0.key < $1.key }.map { (hostPort: $0.key, fingerprint: $0.value) }
    }

    public static func clearAllPinnedFingerprints() {
        UserDefaults.standard.removeObject(forKey: hostPinsDefaultsKey)
    }
}

// MARK: - SSH Binary Wire Helpers (RFC 4251)

struct SSHBinaryReader {
    let data: Data
    var offset: Int

    init(data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    mutating func readByte() -> UInt8? {
        guard offset < data.count else { return nil }
        let b = data[data.startIndex + offset]
        offset += 1
        return b
    }

    mutating func readUInt32() -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let v = data.readUInt32BE(at: offset)
        offset += 4
        return v
    }

    mutating func readBytes(_ count: Int) -> Data? {
        guard count >= 0, offset + count <= data.count else { return nil }
        let start = data.startIndex + offset
        let slice = Data(data[start..<(start + count)])
        offset += count
        return slice
    }

    mutating func readStringData() -> Data? {
        guard let len = readUInt32() else { return nil }
        return readBytes(Int(len))
    }

    mutating func readUTF8String() -> String? {
        guard let bytes = readStringData() else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}

extension Data {
    mutating func appendSSHString(_ value: Data) {
        appendBigEndian(UInt32(value.count))
        append(value)
    }

    mutating func appendSSHString(_ value: String) {
        appendSSHString(Data(value.utf8))
    }

    /// Encodes a positive big-endian integer as an RFC 4251 `mpint`.
    mutating func appendSSHMPInt(_ rawBigEndian: Data) {
        var bytes = Array(rawBigEndian)
        while bytes.first == 0 {
            bytes.removeFirst()
        }
        if bytes.isEmpty {
            appendBigEndian(UInt32(0))
            return
        }
        if (bytes[0] & 0x80) != 0 {
            bytes.insert(0, at: 0)
        }
        appendBigEndian(UInt32(bytes.count))
        append(contentsOf: bytes)
    }
}
