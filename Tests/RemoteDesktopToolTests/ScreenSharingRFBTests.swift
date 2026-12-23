import CommonCrypto
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Network
import SharedModels
import UniformTypeIdentifiers
import XCTest
import zlib
@testable import ScreenSharingRFB

final class ScreenSharingRFBTests: XCTestCase {

    // MARK: - BigUInt & Diffie-Hellman (RFC 2409 Oakley Group 2, 1024-bit)

    private static let oakleyGroup2PrimeHex =
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1" +
        "29024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
        "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245" +
        "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
        "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381" +
        "FFFFFFFFFFFFFFFF"

    private func dataFromHex(_ hex: String) -> Data {
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            let byte = UInt8(hex[idx..<next], radix: 16)!
            data.append(byte)
            idx = next
        }
        return data
    }

    func testBigUIntArithmeticAndModPow() {
        let a = RFBBigUInt(123_456_789_012_345)
        let b = RFBBigUInt(987_654_321_098_765)
        XCTAssertEqual((a + b) - a, b)
        XCTAssertEqual(RFBBigUInt(4).modPow(exponent: RFBBigUInt(13), modulus: RFBBigUInt(497)), RFBBigUInt(445))

        // 1024-bit Diffie-Hellman shared secret commutativity: (g^a)^b mod p == (g^b)^a mod p
        let primeData = dataFromHex(Self.oakleyGroup2PrimeHex)
        let p = RFBBigUInt(bigEndianBytes: primeData)
        let g = RFBBigUInt(2)
        let alicePriv = RFBBigUInt(bigEndianBytes: Data((1...128).map { UInt8(($0 * 37) & 0xFF) }))
        let bobPriv = RFBBigUInt(bigEndianBytes: Data((1...128).map { UInt8(($0 * 73 + 11) & 0xFF) }))

        let alicePub = g.modPow(exponent: alicePriv, modulus: p)
        let bobPub = g.modPow(exponent: bobPriv, modulus: p)

        let sharedAlice = bobPub.modPow(exponent: alicePriv, modulus: p)
        let sharedBob = alicePub.modPow(exponent: bobPriv, modulus: p)

        XCTAssertEqual(sharedAlice, sharedBob)
        XCTAssertEqual(sharedAlice.toBigEndianBytes(paddedTo: 128).count, 128)
    }

    // MARK: - Apple ARD (Security Type 30) & VNC DES (Security Type 2) Auth

    func testAppleARDType30RoundTripDecryption() throws {
        let primeData = dataFromHex(Self.oakleyGroup2PrimeHex)
        let p = RFBBigUInt(bigEndianBytes: primeData)
        let g = RFBBigUInt(2)

        let serverPrivBytes = Data((0..<128).map { UInt8(($0 * 19 + 5) & 0xFF) })
        let serverPriv = RFBBigUInt(bigEndianBytes: serverPrivBytes)
        let serverPub = g.modPow(exponent: serverPriv, modulus: p).toBigEndianBytes(paddedTo: 128)

        let params = RFBAuthentication.ARDServerParameters(
            generator: 2,
            keyLength: 128,
            prime: primeData,
            serverPublicKey: serverPub
        )

        let clientPrivBytes = Data((0..<128).map { UInt8(($0 * 41 + 9) & 0xFF) })
        let padding = Data(repeating: 0xAA, count: 128)

        let response = try RFBAuthentication.makeARDResponse(
            parameters: params,
            username: "macuser",
            password: "s3cret-password!",
            privateKeyOverride: clientPrivBytes,
            paddingOverride: padding
        )

        // Verify wire payload order: 128-byte ciphertext FIRST, then 128-byte client public key.
        XCTAssertEqual(response.encryptedCredentials.count, 128)
        XCTAssertEqual(response.clientPublicKey.count, 128)
        XCTAssertEqual(response.wirePayload.count, 256)
        XCTAssertEqual(response.wirePayload.prefix(128), response.encryptedCredentials)
        XCTAssertEqual(response.wirePayload.suffix(128), response.clientPublicKey)

        // Server side: compute shared secret from clientPub^serverPriv mod p, MD5 -> AES-128-ECB decrypt.
        let clientPubInt = RFBBigUInt(bigEndianBytes: response.clientPublicKey)
        let serverShared = clientPubInt.modPow(exponent: serverPriv, modulus: p).toBigEndianBytes(paddedTo: 128)
        let aesKey = Data(Insecure.MD5.hash(data: serverShared))

        var decrypted = [UInt8](repeating: 0, count: 128)
        var outLen = 0
        let status = aesKey.withUnsafeBytes { keyPtr in
            response.encryptedCredentials.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    inPtr.baseAddress,
                    128,
                    &decrypted,
                    128,
                    &outLen
                )
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        XCTAssertEqual(outLen, 128)

        let recoveredUser = String(bytes: decrypted[0..<64].prefix(while: { $0 != 0 }), encoding: .utf8)
        let recoveredPass = String(bytes: decrypted[64..<128].prefix(while: { $0 != 0 }), encoding: .utf8)
        XCTAssertEqual(recoveredUser, "macuser")
        XCTAssertEqual(recoveredPass, "s3cret-password!")
    }

    func testVNCAuthType2DESAndBitReversal() throws {
        XCTAssertEqual(RFBAuthentication.reverseBits(0b1011_0001), 0b1000_1101)
        XCTAssertEqual(RFBAuthentication.reverseBits(0x01), 0x80)

        let challenge = Data(0..<16)
        let resp1 = try RFBAuthentication.makeVNCAuthResponse(challenge: challenge, password: "password")
        let resp2 = try RFBAuthentication.makeVNCAuthResponse(challenge: challenge, password: "password123")
        // Standard VNC truncates passwords to 8 bytes
        XCTAssertEqual(resp1.count, 16)
        XCTAssertEqual(resp1, resp2)
        XCTAssertNotEqual(resp1, challenge)
    }

    func testSecurityTypeNegotiation() throws {
        let macCreds = RFBCredentials(authMode: .macAccount, username: "alex", password: "pw")
        XCTAssertEqual(try RFBAuthentication.selectSecurityType(offered: [30, 35, 36], credentials: macCreds), .appleARD)
        XCTAssertEqual(try RFBAuthentication.selectSecurityType(offered: [2, 30], credentials: macCreds), .appleARD)

        let vncCreds = RFBCredentials(authMode: .vncPassword, username: "", password: "pw")
        XCTAssertEqual(try RFBAuthentication.selectSecurityType(offered: [30, 2], credentials: vncCreds), .vncAuth)

        XCTAssertThrowsError(try RFBAuthentication.selectSecurityType(offered: [30], credentials: vncCreds)) { error in
            XCTAssertEqual(error as? RFBAuthError, .vncPasswordNotEnabledOnMac)
        }
        XCTAssertThrowsError(try RFBAuthentication.selectSecurityType(offered: [35, 36], credentials: macCreds)) { error in
            XCTAssertEqual(error as? RFBAuthError, .noSupportedSecurityType(offered: [35, 36]))
            XCTAssertTrue(error.localizedDescription.contains("Apple SRP"))
        }
        XCTAssertNil(SavedScreenSharingHost.parseAddress("Studio Mac"))
        XCTAssertEqual(SavedScreenSharingHost.parseAddress("vnc://studio-mac.local")?.hostname, "studio-mac.local")
    }

    // MARK: - Framebuffer & Decoders (Raw, CopyRect, ZRLE, Zlib)

    func testFramebufferRawAndCopyRect() throws {
        let fb = try RFBFramebuffer(width: 4, height: 4)
        // Paint pixel (0,0) = BGRX(10, 20, 30, 255) and (1,0) = BGRX(40, 50, 60, 255)
        let raw = Data([10, 20, 30, 255, 40, 50, 60, 255])
        try fb.applyRaw(x: 0, y: 0, rectWidth: 2, rectHeight: 1, data: raw)

        // CopyRect overlapping downward to (0, 1)
        try fb.applyCopyRect(srcX: 0, srcY: 0, dstX: 0, dstY: 1, rectWidth: 2, rectHeight: 1)

        let row1Offset = 4 * 4
        XCTAssertEqual(Array(fb.pixels[row1Offset..<(row1Offset + 8)]), [10, 20, 30, 255, 40, 50, 60, 255])
        XCTAssertNotNil(fb.makeCGImage())
        XCTAssertNotNil(fb.makeCGImage(cropRect: CGRect(x: 0, y: 0, width: 2, height: 2)))
    }

    func testFramebufferZRLEAllSubencodings() throws {
        // 1. Solid tile (subencoding = 1)
        let fb = try RFBFramebuffer(width: 4, height: 4)
        let solid = Data([1, 0x11, 0x22, 0x33]) // BGR = (0x11, 0x22, 0x33)
        try fb.applyZRLE(x: 0, y: 0, rectWidth: 2, rectHeight: 2, inflatedData: solid, cPixelLength: 3)
        XCTAssertEqual(Array(fb.pixels[0..<4]), [0x11, 0x22, 0x33, 255])
        let row1 = 4 * 4
        XCTAssertEqual(Array(fb.pixels[row1..<(row1 + 4)]), [0x11, 0x22, 0x33, 255])

        // 2. Packed 2-color palette (subencoding = 2): 2 pixels wide x 1 high, indices [0, 1] -> 0b0100_0000 = 0x40
        let packed2 = Data([2, 1, 2, 3, 4, 5, 6, 0x40])
        try fb.applyZRLE(x: 2, y: 0, rectWidth: 2, rectHeight: 1, inflatedData: packed2, cPixelLength: 3)
        XCTAssertEqual(Array(fb.pixels[8..<16]), [1, 2, 3, 255, 4, 5, 6, 255])

        // 3. Plain RLE (subencoding = 128): run of 3 pixels of (9,8,7) + run of 1 pixel of (6,5,4)
        let plainRLE = Data([128, 9, 8, 7, 2, 6, 5, 4, 0])
        try fb.applyZRLE(x: 0, y: 2, rectWidth: 4, rectHeight: 1, inflatedData: plainRLE, cPixelLength: 3)
        let row2 = 2 * 4 * 4
        XCTAssertEqual(Array(fb.pixels[row2..<(row2 + 12)]), [9, 8, 7, 255, 9, 8, 7, 255, 9, 8, 7, 255])
        XCTAssertEqual(Array(fb.pixels[(row2 + 12)..<(row2 + 16)]), [6, 5, 4, 255])

        // 4. Palette RLE (subencoding = 130 -> 2 colors): color 0 x2 (0x80, 1), color 1 x2 (0x81, 1)
        let palRLE = Data([130, 10, 20, 30, 70, 80, 90, 0x80, 1, 0x81, 1])
        try fb.applyZRLE(x: 0, y: 3, rectWidth: 4, rectHeight: 1, inflatedData: palRLE, cPixelLength: 3)
        let row3 = 3 * 4 * 4
        XCTAssertEqual(Array(fb.pixels[row3..<(row3 + 8)]), [10, 20, 30, 255, 10, 20, 30, 255])
        XCTAssertEqual(Array(fb.pixels[(row3 + 8)..<(row3 + 16)]), [70, 80, 90, 255, 70, 80, 90, 255])
    }

    func testPersistentZlibInflaterAcrossChunks() throws {
        var deflater = z_stream()
        XCTAssertEqual(deflateInit_(&deflater, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)), Z_OK)
        defer { deflateEnd(&deflater) }

        func compressChunk(_ input: Data) -> Data {
            let outCapacity = max(input.count * 2, 128)
            var out = [UInt8](repeating: 0, count: outCapacity)
            var written = 0
            input.withUnsafeBytes { inRaw in
                out.withUnsafeMutableBytes { outRaw in
                    deflater.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress!)
                    deflater.avail_in = uInt(input.count)
                    deflater.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress!
                    deflater.avail_out = uInt(outCapacity)
                    let st = deflate(&deflater, Z_SYNC_FLUSH)
                    XCTAssertEqual(st, Z_OK)
                    written = outCapacity - Int(deflater.avail_out)
                }
            }
            return Data(out[0..<written])
        }

        let chunk1 = Data("Hello macOS Screen Sharing! ".utf8)
        let chunk2 = Data("Second persistent zlib chunk across updates.".utf8)

        let inflater = try RFBZlibInflater()
        XCTAssertEqual(try inflater.inflateChunk(compressChunk(chunk1)), chunk1)
        XCTAssertEqual(try inflater.inflateChunk(compressChunk(chunk2)), chunk2)
    }

    // MARK: - KeySym & Address Parsing

    func testKeySymMapperForMacShortcutsAndUnicode() {
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 8, shifted: false), 0x63) // 'c'
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 8, shifted: true), 0x43)  // 'C'
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 36), RFBKeySymMapper.returnKey)
        XCTAssertEqual(RFBKeySymMapper.keySym(forMacKeyCode: 53), RFBKeySymMapper.escape)

        let mods = RFBKeySymMapper.modifierKeySyms(for: [.command, .shift])
        XCTAssertTrue(mods.contains(RFBKeySymMapper.commandLeft))
        XCTAssertTrue(mods.contains(RFBKeySymMapper.shiftLeft))

        XCTAssertEqual(RFBKeySymMapper.keySym(for: UnicodeScalar("A")), 0x41)
        XCTAssertEqual(RFBKeySymMapper.keySym(for: UnicodeScalar("€")), 0x0100_20AC)

        // Every Mac virtual keyCode emitted by Vamp Control's 5-row keyboard (ABC, 123, Fn)
        // and utility-bar shortcuts must resolve cleanly in RFBKeySymMapper.
        let deckKeyCodes: [UInt16] = [
            // Row 1 numbers & grave
            50, 18, 19, 20, 21, 23, 22, 26, 28, 25, 29,
            // Letters a-z
            0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 31, 32, 34, 35, 37, 38, 40, 45, 46,
            // ANSI punctuation
            27, 24, 33, 30, 42, 41, 39, 43, 47, 44,
            // Control, whitespace, navigation, arrows
            36, 48, 49, 51, 53, 115, 116, 117, 119, 121, 123, 124, 125, 126,
            // Function keys F1-F12
            122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111
        ]
        for code in deckKeyCodes {
            XCTAssertNotNil(RFBKeySymMapper.keySym(forMacKeyCode: code, shifted: false), "Unshifted keyCode \(code) missing")
            XCTAssertNotNil(RFBKeySymMapper.keySym(forMacKeyCode: code, shifted: true), "Shifted keyCode \(code) missing")
        }
    }

    func testScreenSharingAddressParsing() {
        let p1 = SavedScreenSharingHost.parseAddress("192.168.1.20")
        XCTAssertEqual(p1?.hostname, "192.168.1.20")
        XCTAssertEqual(p1?.port, 5900)

        let p2 = SavedScreenSharingHost.parseAddress("vnc://studio.local:5901")
        XCTAssertEqual(p2?.hostname, "studio.local")
        XCTAssertEqual(p2?.port, 5901)

        let p3 = SavedScreenSharingHost.parseAddress("alex@100.64.10.2:5900")
        XCTAssertEqual(p3?.hostname, "100.64.10.2")
        XCTAssertEqual(p3?.port, 5900)

        let p4 = SavedScreenSharingHost.parseAddress("[fd7a:115c:a1e0::1]:5902")
        XCTAssertEqual(p4?.hostname, "fd7a:115c:a1e0::1")
        XCTAssertEqual(p4?.port, 5902)

        XCTAssertNil(SavedScreenSharingHost.parseAddress("   "))
        XCTAssertNil(SavedScreenSharingHost.parseAddress("my-mac.local:99999"))

        let tsHost = SavedScreenSharingHost(displayName: "Studio", hostname: "mac.tailnet.ts.net")
        XCTAssertTrue(tsHost.isTailscale)
    }

    // MARK: - 4096-bit Modern macOS screensharingd ARD DH Test

    func testAppleARDType30Supports4096BitPrimeQuickly() throws {
        // Construct a 512-byte (4096-bit) odd modulus mimicking modern macOS screensharingd (generator=5, keyLength=512).
        var primeBytes = [UInt8](repeating: 0xFF, count: 512)
        primeBytes[1] = 0xD7
        primeBytes[511] = 0xFD
        let primeData = Data(primeBytes)
        let p = RFBBigUInt(bigEndianBytes: primeData)
        let g = RFBBigUInt(5)

        let serverPriv = RFBBigUInt(bigEndianBytes: Data((0..<32).map { UInt8(($0 * 17 + 3) & 0xFF) }))
        let serverPub = g.modPow(exponent: serverPriv, modulus: p).toBigEndianBytes(paddedTo: 512)

        let params = RFBAuthentication.ARDServerParameters(
            generator: 5,
            keyLength: 512,
            prime: primeData,
            serverPublicKey: serverPub
        )

        let response = try RFBAuthentication.makeARDResponse(
            parameters: params,
            username: "studio",
            password: "mac-password-4096"
        )
        XCTAssertEqual(response.encryptedCredentials.count, 128)
        XCTAssertEqual(response.clientPublicKey.count, 512)
        XCTAssertEqual(response.wirePayload.count, 640)

        let clientPubInt = RFBBigUInt(bigEndianBytes: response.clientPublicKey)
        let serverShared = clientPubInt.modPow(exponent: serverPriv, modulus: p).toBigEndianBytes(paddedTo: 512)
        let aesKey = Data(Insecure.MD5.hash(data: serverShared))

        var decrypted = [UInt8](repeating: 0, count: 128)
        var outLen = 0
        let status = aesKey.withUnsafeBytes { keyPtr in
            response.encryptedCredentials.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES128),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    inPtr.baseAddress,
                    128,
                    &decrypted,
                    128,
                    &outLen
                )
            }
        }
        XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
        XCTAssertEqual(String(bytes: decrypted[0..<64].prefix(while: { $0 != 0 }), encoding: .utf8), "studio")
        XCTAssertEqual(String(bytes: decrypted[64..<128].prefix(while: { $0 != 0 }), encoding: .utf8), "mac-password-4096")
    }

    // MARK: - Tight/JPEG & CursorWithAlpha Decoders

    func testTightDecoderFillPaletteGradientAndJPEG() async throws {
        let fb = try RFBFramebuffer(width: 8, height: 8)
        let decoder = try RFBTightDecoder()

        final class ByteCursor: @unchecked Sendable {
            let data: Data
            var pos = 0
            init(_ data: Data) { self.data = data }
            func read(_ n: Int) -> Data {
                defer { pos += n }
                return Data(data[pos..<(pos + n)])
            }
        }

        // 1. FillCompression (0x80) with RGB = (200, 100, 50)
        let fillReader = ByteCursor(Data([0x80, 200, 100, 50]))
        _ = try await decoder.decodeRectangle(x: 0, y: 0, rectWidth: 2, rectHeight: 2, into: fb) { fillReader.read($0) }
        XCTAssertEqual(Array(fb.pixels[0..<4]), [50, 100, 200, 255])

        // 2. PaletteFilter (2 colors: RGB(10,20,30) and RGB(40,50,60), 1-bit packed [0, 1] -> 0x40)
        let palReader = ByteCursor(Data([0x40, 0x01, 0x01, 10, 20, 30, 40, 50, 60, 0x40]))
        _ = try await decoder.decodeRectangle(x: 2, y: 0, rectWidth: 2, rectHeight: 1, into: fb) { palReader.read($0) }
        XCTAssertEqual(Array(fb.pixels[8..<16]), [30, 20, 10, 255, 60, 50, 40, 255])

        // 3. GradientFilter (2x1 rect, delta0=(10,20,30), delta1=(5,5,5) -> pixel1=(15,25,35))
        let gradReader = ByteCursor(Data([0x40, 0x02, 10, 20, 30, 5, 5, 5]))
        _ = try await decoder.decodeRectangle(x: 4, y: 0, rectWidth: 2, rectHeight: 1, into: fb) { gradReader.read($0) }
        XCTAssertEqual(Array(fb.pixels[16..<24]), [30, 20, 10, 255, 35, 25, 15, 255])

        // 4. JPEG subencoding (0x90) via real ImageIO JPEG encode/decode round-trip
        guard let srcImg = fb.makeCGImage(cropRect: CGRect(x: 0, y: 0, width: 2, height: 2)) else {
            return XCTFail("Failed to create source image")
        }
        let jpegMutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpegMutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return XCTFail("Failed to create JPEG destination")
        }
        CGImageDestinationAddImage(dest, srcImg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let jpegBytes = jpegMutable as Data

        var jpegWire = Data([0x90])
        // Encode compact length (1 or 2 bytes)
        let len = jpegBytes.count
        if len < 0x80 {
            jpegWire.append(UInt8(len))
        } else {
            jpegWire.append(UInt8((len & 0x7F) | 0x80))
            jpegWire.append(UInt8((len >> 7) & 0x7F))
        }
        jpegWire.append(jpegBytes)
        let jpegReader = ByteCursor(jpegWire)
        _ = try await decoder.decodeRectangle(x: 0, y: 4, rectWidth: 2, rectHeight: 2, into: fb) { jpegReader.read($0) }
        XCTAssertNotNil(fb.makeCGImage())
    }

    func testCursorAndCursorWithAlphaDecoders() {
        let rich = RFBCursorDecoder.makeCursorImage(
            width: 2,
            height: 2,
            bgrxPixels: Data([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255]),
            bitmask: Data([0b1100_0000, 0b1000_0000])
        )
        XCTAssertEqual(rich?.width, 2)
        XCTAssertEqual(rich?.height, 2)

        let alpha = RFBCursorDecoder.makeAlphaCursorImage(
            width: 2,
            height: 2,
            premultipliedRGBA: Data(repeating: 0x80, count: 16)
        )
        XCTAssertEqual(alpha?.width, 2)
        XCTAssertEqual(alpha?.height, 2)
    }

    // MARK: - SSH Ed25519 Key Store & iCloud Merge

    func testSSHEd25519AuthorizedKeyFormatAndFingerprint() {
        let key = Curve25519.Signing.PrivateKey()
        let line = SSHTunnelKeyStore.authorizedKeysLine(for: key, comment: "test-vamp")
        XCTAssertTrue(line.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
        XCTAssertTrue(line.hasSuffix(" test-vamp"))

        let fp = SSHTunnelKeyStore.sha256Fingerprint(ofKeyBlob: SSHTunnelKeyStore.publicKeyBlob(for: key.publicKey))
        XCTAssertTrue(fp.hasPrefix("SHA256:"))
        XCTAssertGreaterThan(fp.count, 32)
    }

    @MainActor
    func testICloudLibraryMergeRespectsTombstonesAndNewestTimestamp() {
        let suiteName = "ScreenSharingMergeTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm = ScreenSharingLibraryViewModel(defaults: defaults, cloudStore: nil)
        let idA = UUID()
        let idB = UUID()
        let idDeleted = UUID()

        let older = SavedScreenSharingHost(id: idA, displayName: "Old Studio", hostname: "10.0.0.2", lastConnected: Date(timeIntervalSince1970: 100))
        let deleted = SavedScreenSharingHost(id: idDeleted, displayName: "Gone", hostname: "10.0.0.9")
        vm.saveHost(older, password: nil)
        vm.saveHost(deleted, password: nil)
        vm.forgetHost(idDeleted)

        let newerRemoteA = SavedScreenSharingHost(id: idA, displayName: "New Studio", hostname: "10.0.0.2", lastConnected: Date(timeIntervalSince1970: 500))
        let remoteB = SavedScreenSharingHost(id: idB, displayName: "Mac Mini", hostname: "100.64.0.8", lastConnected: Date(timeIntervalSince1970: 300))
        vm.mergeCloudHosts([newerRemoteA, remoteB, deleted], remoteDeleted: [])

        XCTAssertEqual(vm.savedHosts.count, 2)
        XCTAssertEqual(vm.savedHosts.first?.displayName, "New Studio")
        XCTAssertTrue(vm.savedHosts.contains(where: { $0.id == idB }))
        XCTAssertFalse(vm.savedHosts.contains(where: { $0.id == idDeleted }))
    }

    // MARK: - End-to-End Loopback TCP RFB Session Integration Test

    @MainActor
    func testEndToEndLoopbackRFB3889SessionHandshakeAndFrameUpdate() async throws {
        // Start an in-process loopback mock RFB 003.889 server over real TCP sockets.
        let listener = try NWListener(using: .tcp)
        let serverQueue = DispatchQueue(label: "test.rfb.mockserver")

        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let p = listener.port?.rawValue {
                    cont.resume(returning: p)
                } else if case .failed(let e) = state {
                    cont.resume(throwing: e)
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: serverQueue)
                // Send Apple RFB 003.889 banner
                conn.send(content: Data("RFB 003.889\n".utf8), completion: .contentProcessed { _ in
                    // Read 12-byte client version
                    conn.receive(minimumIncompleteLength: 12, maximumLength: 12) { _, _, _, _ in
                        // Offer Security Type 1 (None)
                        conn.send(content: Data([1, 1]), completion: .contentProcessed { _ in
                            // Read chosen security type (1 byte)
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                                // SecurityResult = 0 (OK)
                                conn.send(content: Data([0, 0, 0, 0]), completion: .contentProcessed { _ in
                                    // Read ClientInit (1 byte)
                                    conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                                        // Send ServerInit: 4x4 desktop named "MockMac"
                                        var initMsg = Data()
                                        initMsg.appendBigEndian(UInt16(4))
                                        initMsg.appendBigEndian(UInt16(4))
                                        initMsg.append(RFBPixelFormat.bgra32Little.encode())
                                        let name = Data("MockMac".utf8)
                                        initMsg.appendBigEndian(UInt32(name.count))
                                        initMsg.append(name)
                                        conn.send(content: initMsg, completion: .contentProcessed { _ in
                                            // Send 1 FramebufferUpdate with 1 Raw 4x4 rect + 1 ServerCutText
                                            var update = Data([0, 0, 0, 1]) // FramebufferUpdate, 1 rect
                                            update.appendBigEndian(UInt16(0)) // x
                                            update.appendBigEndian(UInt16(0)) // y
                                            update.appendBigEndian(UInt16(4)) // w
                                            update.appendBigEndian(UInt16(4)) // h
                                            update.appendBigEndian(UInt32(0)) // Raw encoding
                                            update.append(Data(repeating: 0x7F, count: 4 * 4 * 4))
                                            // Append ServerCutText ("hello-mac")
                                            let clip = Data("hello-mac".utf8)
                                            update.append(contentsOf: [3, 0, 0, 0])
                                            update.appendBigEndian(UInt32(clip.count))
                                            update.append(clip)
                                            conn.send(content: update, completion: .contentProcessed { _ in })
                                        })
                                    }
                                })
                            }
                        })
                    }
                })
            }
            listener.start(queue: serverQueue)
        }
        defer { listener.cancel() }

        let session = RFBClientSession()
        var receivedClipboard: String?
        session.onRemoteClipboard = { receivedClipboard = $0 }
        session.connect(host: "127.0.0.1", port: port, credentials: RFBCredentials(authMode: .none))
        defer { session.disconnect() }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if session.latestFrame != nil && receivedClipboard == "hello-mac" {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(session.desktopName, "MockMac")
        XCTAssertEqual(session.desktopSize, CGSize(width: 4, height: 4))
        XCTAssertNotNil(session.latestFrame)
        XCTAssertEqual(receivedClipboard, "hello-mac")
    }

    // MARK: - Security Audit Regression Tests

    func testZlibBombDecompressionLimitIsEnforced() throws {
        // Compress 200 KiB of zeros (~250 bytes compressed) and enforce a 4 KiB output cap.
        let zeros = Data(repeating: 0, count: 200 * 1024)
        var deflater = z_stream()
        XCTAssertEqual(deflateInit_(&deflater, Z_BEST_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)), Z_OK)
        defer { deflateEnd(&deflater) }

        let cap = 16_384
        var out = [UInt8](repeating: 0, count: cap)
        var written = 0
        zeros.withUnsafeBytes { inRaw in
            out.withUnsafeMutableBytes { outRaw in
                deflater.next_in = UnsafeMutablePointer(mutating: inRaw.bindMemory(to: Bytef.self).baseAddress!)
                deflater.avail_in = uInt(zeros.count)
                deflater.next_out = outRaw.bindMemory(to: Bytef.self).baseAddress!
                deflater.avail_out = uInt(cap)
                XCTAssertEqual(deflate(&deflater, Z_SYNC_FLUSH), Z_OK)
                written = cap - Int(deflater.avail_out)
            }
        }
        let compressedBomb = Data(out[0..<written])
        XCTAssertLessThan(compressedBomb.count, 2048)

        let inflater = try RFBZlibInflater()
        XCTAssertThrowsError(try inflater.inflateChunk(compressedBomb, expectedOutputBytes: 4096, maxOutputBytes: 4096)) { err in
            XCTAssertEqual(err as? RFBDecoderError, .decompressionLimitExceeded)
        }
    }

    func testDirectRFBBlocksPublicIPsAndAllowsPrivateNetworks() async {
        // Allowed: LAN, loopback, Tailscale CGNAT/ULA, .local, .ts.net
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("127.0.0.1"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("::1"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("localhost"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("192.168.1.42"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("10.0.0.8"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("172.20.10.4"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("100.64.12.34"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("fd7a:115c:a1e0::1"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("studio-mac.local"))
        XCTAssertTrue(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("macbook.tailnet.ts.net"))

        // Blocked: public internet IPv4 & IPv6
        XCTAssertFalse(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("8.8.8.8"))
        XCTAssertFalse(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("1.1.1.1"))
        XCTAssertFalse(RFBNetworkSecurityPolicy.isPrivateOrLoopbackHost("2606:4700:4700::1111"))

        do {
            try await RFBNetworkSecurityPolicy.validateDirectRFBHost("8.8.8.8")
            XCTFail("Expected public IPv4 to be blocked for direct unencrypted RFB")
        } catch let error as RFBNetworkSecurityPolicy.PublicNetworkBlocked {
            XCTAssertEqual(error.host, "8.8.8.8")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTightDecoderRejectsOutOfBoundsRectangleBeforeReading() async throws {
        let fb = try RFBFramebuffer(width: 4, height: 4)
        let decoder = try RFBTightDecoder()
        do {
            _ = try await decoder.decodeRectangle(x: 2, y: 2, rectWidth: 4, rectHeight: 4, into: fb) { _ in
                XCTFail("Must not read wire bytes for an out-of-bounds rectangle")
                return Data()
            }
            XCTFail("Expected rectOutOfBounds")
        } catch let err as RFBDecoderError {
            XCTAssertEqual(err, .rectOutOfBounds(x: 2, y: 2, width: 4, height: 4, fbWidth: 4, fbHeight: 4))
        }
    }
}

final class RFBHeldKeysTests: XCTestCase {
    private func flat(_ events: [(sym: UInt32, down: Bool)]) -> [String] {
        events.map { "\(String($0.sym, radix: 16))\($0.down ? "+" : "-")" }
    }

    func testReleasingShiftBeforeTheLetterStillReleasesShift() {
        var keys = RFBHeldKeys()
        XCTAssertEqual(flat(keys.events(keyCode: 0, action: .down, modifiers: [.shift])), ["ffe1+", "41+"])
        XCTAssertEqual(flat(keys.events(keyCode: 0, action: .up, modifiers: [])), ["41-", "ffe1-"])
        XCTAssertEqual(flat(keys.events(keyCode: 0, action: .up, modifiers: [])), [], "nothing is held any more")
    }

    func testModifierStaysDownWhileAnotherKeyHoldsIt() {
        var keys = RFBHeldKeys()
        _ = keys.events(keyCode: 0, action: .down, modifiers: [.command])
        _ = keys.events(keyCode: 1, action: .down, modifiers: [.command])
        XCTAssertEqual(flat(keys.events(keyCode: 0, action: .up, modifiers: [.command])), ["61-"])
        XCTAssertEqual(flat(keys.events(keyCode: 1, action: .up, modifiers: [])), ["73-", "ffeb-"])
    }
}
