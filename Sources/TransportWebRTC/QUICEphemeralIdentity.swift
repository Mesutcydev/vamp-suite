#if canImport(Network) && canImport(Security) && canImport(CryptoKit) && canImport(CommonCrypto)
import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Generates an ephemeral in-memory ECDSA P-256 self-signed X.509 v3 certificate
/// and wraps it into a `sec_identity_t` for TLS 1.3 QUIC listeners without touching
/// the user's Keychain or invoking external tools.
///
/// The host embeds `certificateSHA256Hex` inside the signed `QUICSessionDescriptor`
/// answer; the client pins that exact SHA-256 digest in its TLS verify callback.
public struct QUICEphemeralIdentity: @unchecked Sendable {
    public let secIdentity: sec_identity_t
    public let certificateDER: Data
    public let certificateSHA256Hex: String

    public static func generate(commonName: String = "vamp-quic") throws -> QUICEphemeralIdentity {
        let key = P256.Signing.PrivateKey()
        let pubX963 = key.publicKey.x963Representation
        let rawPriv = key.rawRepresentation

        let oidECDSAWithSHA256 = DER.oid([1, 2, 840, 10045, 4, 3, 2])
        let oidECPublicKey = DER.oid([1, 2, 840, 10045, 2, 1])
        let oidPrime256v1 = DER.oid([1, 2, 840, 10045, 3, 1, 7])
        let oidCN = DER.oid([2, 5, 4, 3])

        let name = DER.seq([DER.set([DER.seq([oidCN, DER.utf8(commonName)])])])
        let validity = DER.seq([
            DER.utcTime(Date(timeIntervalSinceNow: -3600)),
            DER.utcTime(Date(timeIntervalSinceNow: 86400 * 7))
        ])
        let spki = DER.seq([DER.seq([oidECPublicKey, oidPrime256v1]), DER.bitString(pubX963)])
        var serialBytes = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        serialBytes[0] = (serialBytes[0] & 0x7F) | 0x01
        let tbs = DER.seq([
            DER.ctx(0, DER.int(2)), // X.509 v3
            DER.int(serialBytes),
            DER.seq([oidECDSAWithSHA256]),
            name,
            validity,
            name,
            spki
        ])
        let sig = try key.signature(for: tbs).derRepresentation
        let certDER = DER.seq([tbs, DER.seq([oidECDSAWithSHA256]), DER.bitString(sig)])

        let ecPrivKey = DER.seq([
            DER.int(1),
            DER.octet(rawPriv),
            DER.ctx(0, oidPrime256v1),
            DER.ctx(1, DER.bitString(pubX963))
        ])
        let pkcs8 = DER.seq([
            DER.int(0),
            DER.seq([oidECPublicKey, oidPrime256v1]),
            DER.octet(ecPrivKey)
        ])

        let pfx = try buildPKCS12(pkcs8: pkcs8, certDER: certDER, password: "vamp")
        var options: [String: Any] = [
            kSecImportExportPassphrase as String: "vamp"
        ]
        #if os(macOS)
        if #available(macOS 15.0, *) {
            options[kSecImportToMemoryOnly as String] = true
        } else {
            // Prior to macOS 15, SecPKCS12Import writes imported identities into the user's
            // login Keychain (polluting it on every session and failing in sandboxed Store builds).
            // Refuse here so QUICPeerConnection falls back cleanly to TLS-PSK TCP on macOS 13-14.
            throw WebRTCSessionError.peerConnectionFailed(
                "In-memory ephemeral QUIC TLS identity requires macOS 15 or newer"
            )
        }
        #endif

        var items: CFArray?
        let status = SecPKCS12Import(pfx as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let rawIdentity = first[kSecImportItemIdentity as String] else {
            throw WebRTCSessionError.peerConnectionFailed(
                "Failed to construct ephemeral QUIC TLS identity (OSStatus \(status))"
            )
        }
        // swiftlint:disable:next force_cast
        let secId = rawIdentity as! SecIdentity
        guard let nwIdentity = sec_identity_create(secId) else {
            throw WebRTCSessionError.peerConnectionFailed("Failed to wrap SecIdentity for QUIC")
        }

        let digest = SHA256.hash(data: certDER)
        let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
        return QUICEphemeralIdentity(
            secIdentity: nwIdentity,
            certificateDER: certDER,
            certificateSHA256Hex: sha256Hex
        )
    }

    /// Computes the lowercase hex SHA-256 digest of the leaf certificate in a `sec_trust_t`.
    public static func leafCertificateSHA256Hex(from trust: sec_trust_t) -> String? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: der)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Minimal ASN.1 DER & PKCS#12 Helpers

    private enum DER {
        static func length(_ n: Int) -> Data {
            if n < 0x80 { return Data([UInt8(n)]) }
            var bytes: [UInt8] = []
            var v = n
            while v > 0 {
                bytes.insert(UInt8(v & 0xFF), at: 0)
                v >>= 8
            }
            return Data([0x80 | UInt8(bytes.count)] + bytes)
        }

        static func tlv(_ tag: UInt8, _ content: Data) -> Data {
            Data([tag]) + length(content.count) + content
        }

        static func seq(_ items: [Data]) -> Data {
            tlv(0x30, items.reduce(Data(), +))
        }

        static func set(_ items: [Data]) -> Data {
            tlv(0x31, items.reduce(Data(), +))
        }

        static func int(_ bytes: Data) -> Data {
            var b = bytes
            while b.count > 1 && b[0] == 0 && (b[1] & 0x80) == 0 {
                b.removeFirst()
            }
            if (b.first ?? 0) & 0x80 != 0 {
                b.insert(0x00, at: 0)
            }
            return tlv(0x02, b)
        }

        static func int(_ v: Int) -> Data {
            if v == 0 { return tlv(0x02, Data([0])) }
            var bytes: [UInt8] = []
            var n = v
            while n > 0 {
                bytes.insert(UInt8(n & 0xFF), at: 0)
                n >>= 8
            }
            return int(Data(bytes))
        }

        static func octet(_ d: Data) -> Data { tlv(0x04, d) }
        static func bitString(_ d: Data) -> Data { tlv(0x03, Data([0x00]) + d) }
        static func utf8(_ s: String) -> Data { tlv(0x0C, Data(s.utf8)) }

        static func ctx(_ n: UInt8, _ d: Data, constructed: Bool = true) -> Data {
            tlv((constructed ? 0xA0 : 0x80) | n, d)
        }

        static func oid(_ arcs: [UInt32]) -> Data {
            var out = Data([UInt8(arcs[0] * 40 + arcs[1])])
            for arc in arcs.dropFirst(2) {
                var v = arc
                var chunk: [UInt8] = [UInt8(v & 0x7F)]
                v >>= 7
                while v > 0 {
                    chunk.insert(UInt8((v & 0x7F) | 0x80), at: 0)
                    v >>= 7
                }
                out.append(contentsOf: chunk)
            }
            return tlv(0x06, out)
        }

        static func utcTime(_ date: Date) -> Data {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            return tlv(0x17, Data(formatter.string(from: date).utf8))
        }
    }

    private static func buildPKCS12(pkcs8: Data, certDER: Data, password: String) throws -> Data {
        let oidData = DER.oid([1, 2, 840, 113549, 1, 7, 1])
        let oidShroudedKeyBag = DER.oid([1, 2, 840, 113549, 1, 12, 10, 1, 2])
        let oidCertBag = DER.oid([1, 2, 840, 113549, 1, 12, 10, 1, 3])
        let oidX509Cert = DER.oid([1, 2, 840, 113549, 1, 9, 22, 1])
        let oidLocalKeyID = DER.oid([1, 2, 840, 113549, 1, 9, 21])
        let oidPBE3DES = DER.oid([1, 2, 840, 113549, 1, 12, 1, 3])
        let oidSHA1 = DER.oid([1, 3, 14, 3, 2, 26])

        let keySalt = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        let encryptedPKCS8 = try encrypt3DES(plaintext: pkcs8, password: password, salt: keySalt, iterations: 1)
        let epki = DER.seq([
            DER.seq([oidPBE3DES, DER.seq([DER.octet(keySalt), DER.int(1)])]),
            DER.octet(encryptedPKCS8)
        ])

        let localKeyIDAttr = DER.set([DER.seq([oidLocalKeyID, DER.set([DER.octet(Data([1, 2, 3, 4]))])])])
        let keyBag = DER.seq([oidShroudedKeyBag, DER.ctx(0, epki), localKeyIDAttr])
        let certBagValue = DER.seq([oidX509Cert, DER.ctx(0, DER.octet(certDER))])
        let certBag = DER.seq([oidCertBag, DER.ctx(0, certBagValue), localKeyIDAttr])

        let safeContents = DER.seq([keyBag, certBag])
        let authSafeContent = DER.seq([DER.seq([oidData, DER.ctx(0, DER.octet(safeContents))])])
        let authSafe = DER.seq([oidData, DER.ctx(0, DER.octet(authSafeContent))])

        let macSalt = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        let macKey = pkcs12KDF(password: password, salt: macSalt, iterations: 1, id: 3, length: 20)
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: authSafeContent, using: SymmetricKey(data: macKey)))
        let macData = DER.seq([
            DER.seq([DER.seq([oidSHA1, DER.tlv(0x05, Data())]), DER.octet(mac)]),
            DER.octet(macSalt),
            DER.int(1)
        ])
        return DER.seq([DER.int(3), authSafe, macData])
    }

    private static func pkcs12KDF(password: String, salt: Data, iterations: Int, id: UInt8, length: Int) -> Data {
        let v = 64
        let dBlock = Data(repeating: id, count: v)
        var pwd = Data()
        for ch in password.utf16 {
            pwd.append(UInt8(ch >> 8))
            pwd.append(UInt8(ch & 0xFF))
        }
        pwd.append(contentsOf: [0, 0])

        func pad(_ d: Data) -> Data {
            if d.isEmpty { return Data() }
            let n = v * ((d.count + v - 1) / v)
            var out = Data(capacity: n)
            while out.count < n { out.append(d) }
            return Data(out.prefix(n))
        }

        var combined = pad(salt) + pad(pwd)
        var out = Data()
        while out.count < length {
            var a = Data(Insecure.SHA1.hash(data: dBlock + combined))
            for _ in 1..<iterations {
                a = Data(Insecure.SHA1.hash(data: a))
            }
            out.append(a)
            if out.count >= length { break }
            let b = pad(a)
            for chunkStart in stride(from: 0, to: combined.count, by: v) {
                var carry = 1
                for k in stride(from: v - 1, through: 0, by: -1) {
                    let sum = Int(combined[chunkStart + k]) + Int(b[k]) + carry
                    combined[chunkStart + k] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
        return Data(out.prefix(length))
    }

    private static func encrypt3DES(plaintext: Data, password: String, salt: Data, iterations: Int) throws -> Data {
        let key = pkcs12KDF(password: password, salt: salt, iterations: iterations, id: 1, length: 24)
        let iv = pkcs12KDF(password: password, salt: salt, iterations: iterations, id: 2, length: 8)
        var out = Data(count: plaintext.count + kCCBlockSize3DES)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithm3DES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            plaintext.count,
                            outBuf.baseAddress,
                            outBuf.count,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw WebRTCSessionError.peerConnectionFailed("PKCS#12 3DES encryption failed (\(status))")
        }
        return Data(out.prefix(outLen))
    }
}
#endif
