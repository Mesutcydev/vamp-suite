import Foundation

/// Standard RFB pixel format (16 bytes on the wire).
public struct RFBPixelFormat: Equatable, Sendable {
    public var bitsPerPixel: UInt8
    public var depth: UInt8
    public var bigEndian: Bool
    public var trueColor: Bool
    public var redMax: UInt16
    public var greenMax: UInt16
    public var blueMax: UInt16
    public var redShift: UInt8
    public var greenShift: UInt8
    public var blueShift: UInt8

    /// Native 32-bit little-endian BGRX format (bytes in memory: B, G, R, X).
    /// Matches CoreGraphics `kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst`
    /// with zero per-pixel byte swapping and 3-byte ZRLE CPIXEL packing.
    public static let bgra32Little = RFBPixelFormat(
        bitsPerPixel: 32,
        depth: 24,
        bigEndian: false,
        trueColor: true,
        redMax: 255,
        greenMax: 255,
        blueMax: 255,
        redShift: 16,
        greenShift: 8,
        blueShift: 0
    )

    public init(
        bitsPerPixel: UInt8,
        depth: UInt8,
        bigEndian: Bool,
        trueColor: Bool,
        redMax: UInt16,
        greenMax: UInt16,
        blueMax: UInt16,
        redShift: UInt8,
        greenShift: UInt8,
        blueShift: UInt8
    ) {
        self.bitsPerPixel = bitsPerPixel
        self.depth = depth
        self.bigEndian = bigEndian
        self.trueColor = trueColor
        self.redMax = redMax
        self.greenMax = greenMax
        self.blueMax = blueMax
        self.redShift = redShift
        self.greenShift = greenShift
        self.blueShift = blueShift
    }

    public var bytesPerPixel: Int { Int(bitsPerPixel) / 8 }

    /// RFC 6143 §7.7.6: CPIXEL is 3 bytes when bpp == 32, trueColor == true, depth <= 24,
    /// and all RGB bits fit in either the lowest 3 bytes or highest 3 bytes.
    public var zrleCPixelLength: Int {
        guard trueColor, bitsPerPixel == 32, depth <= 24 else {
            return max(bytesPerPixel, 1)
        }
        let rMask = UInt32(redMax) << UInt32(redShift)
        let gMask = UInt32(greenMax) << UInt32(greenShift)
        let bMask = UInt32(blueMax) << UInt32(blueShift)
        let combined = rMask | gMask | bMask
        if (combined & 0xFF00_0000) == 0 || (combined & 0x0000_00FF) == 0 {
            return 3
        }
        return 4
    }

    public func encode() -> Data {
        var bytes = Data(capacity: 16)
        bytes.append(bitsPerPixel)
        bytes.append(depth)
        bytes.append(bigEndian ? 1 : 0)
        bytes.append(trueColor ? 1 : 0)
        bytes.appendBigEndian(redMax)
        bytes.appendBigEndian(greenMax)
        bytes.appendBigEndian(blueMax)
        bytes.append(redShift)
        bytes.append(greenShift)
        bytes.append(blueShift)
        bytes.append(contentsOf: [0, 0, 0]) // 3-byte padding
        return bytes
    }

    public static func decode(from data: Data, offset: Int = 0) -> RFBPixelFormat? {
        guard offset + 16 <= data.count else { return nil }
        let base = data.startIndex + offset
        return RFBPixelFormat(
            bitsPerPixel: data[base],
            depth: data[base + 1],
            bigEndian: data[base + 2] != 0,
            trueColor: data[base + 3] != 0,
            redMax: data.readUInt16BE(at: offset + 4),
            greenMax: data.readUInt16BE(at: offset + 6),
            blueMax: data.readUInt16BE(at: offset + 8),
            redShift: data[base + 10],
            greenShift: data[base + 11],
            blueShift: data[base + 12]
        )
    }
}

/// RFB encodings and pseudo-encodings (signed 32-bit big-endian on the wire).
public enum RFBEncoding: Int32, Sendable {
    case raw = 0
    case copyRect = 1
    case zlib = 6
    case tight = 7
    case zrle = 16
    /// JPEG quality level 6 (for Tight encoding: -32 = lowest, -23 = highest).
    case jpegQuality6 = -26
    /// Compression level 6 (for Tight/Zlib: -256 = lowest, -247 = highest).
    case compressionLevel6 = -250
    case desktopSize = -223
    case lastRect = -224
    case cursor = -239
    case extendedDesktopSize = -308
    case continuousUpdates = -313
    case cursorWithAlpha = -314
}

/// Represents a single display reported by ExtendedDesktopSize (`-308`).
public struct RFBScreen: Equatable, Hashable, Identifiable, Sendable {
    public let id: UInt32
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let flags: UInt32

    public init(id: UInt32, x: Int, y: Int, width: Int, height: Int, flags: UInt32 = 0) {
        self.id = id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.flags = flags
    }

    public func displayTitle(index: Int) -> String {
        let primaryTag = (x == 0 && y == 0) ? " (Primary)" : ""
        return "Display \(index + 1)\(primaryTag) · \(width)×\(height)"
    }
}

public enum RFBMouseButtonMask {
    public static let left: UInt8 = 1 << 0
    public static let middle: UInt8 = 1 << 1
    public static let right: UInt8 = 1 << 2
    public static let scrollUp: UInt8 = 1 << 3
    public static let scrollDown: UInt8 = 1 << 4
    public static let scrollLeft: UInt8 = 1 << 5
    public static let scrollRight: UInt8 = 1 << 6
}

/// Wire builders for RFB client-to-server messages.
public enum RFBWireMessage {
    public static func setPixelFormat(_ format: RFBPixelFormat) -> Data {
        var data = Data(capacity: 20)
        data.append(0) // message-type = SetPixelFormat
        data.append(contentsOf: [0, 0, 0]) // padding
        data.append(format.encode())
        return data
    }

    public static func setEncodings(_ encodings: [RFBEncoding]) -> Data {
        var data = Data(capacity: 4 + encodings.count * 4)
        data.append(2) // message-type = SetEncodings
        data.append(0) // padding
        data.appendBigEndian(UInt16(encodings.count))
        for encoding in encodings {
            data.appendBigEndian(UInt32(bitPattern: encoding.rawValue))
        }
        return data
    }

    public static func framebufferUpdateRequest(
        incremental: Bool,
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16
    ) -> Data {
        var data = Data(capacity: 10)
        data.append(3) // message-type = FramebufferUpdateRequest
        data.append(incremental ? 1 : 0)
        data.appendBigEndian(x)
        data.appendBigEndian(y)
        data.appendBigEndian(width)
        data.appendBigEndian(height)
        return data
    }

    public static func keyEvent(keysym: UInt32, down: Bool) -> Data {
        var data = Data(capacity: 8)
        data.append(4) // message-type = KeyEvent
        data.append(down ? 1 : 0)
        data.append(contentsOf: [0, 0]) // padding
        data.appendBigEndian(keysym)
        return data
    }

    public static func pointerEvent(x: UInt16, y: UInt16, buttonMask: UInt8) -> Data {
        var data = Data(capacity: 6)
        data.append(5) // message-type = PointerEvent
        data.append(buttonMask)
        data.appendBigEndian(x)
        data.appendBigEndian(y)
        return data
    }

    public static func clientCutText(_ text: String) -> Data {
        // RFB 3.8 ClientCutText uses ISO-8859-1 (Latin-1); replace non-Latin-1 characters gracefully.
        let latin1 = text.data(using: .isoLatin1, allowLossyConversion: true) ?? Data()
        var data = Data(capacity: 8 + latin1.count)
        data.append(6) // message-type = ClientCutText
        data.append(contentsOf: [0, 0, 0]) // padding
        data.appendBigEndian(UInt32(latin1.count))
        data.append(latin1)
        return data
    }

    public static func enableContinuousUpdates(
        enable: Bool,
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16
    ) -> Data {
        var data = Data(capacity: 10)
        data.append(150) // message-type = EnableContinuousUpdates
        data.append(enable ? 1 : 0)
        data.appendBigEndian(x)
        data.appendBigEndian(y)
        data.appendBigEndian(width)
        data.appendBigEndian(height)
        return data
    }
}

// MARK: - Big-Endian Data Helpers

public extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        let idx = startIndex + offset
        return (UInt16(self[idx]) << 8) | UInt16(self[idx + 1])
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        let idx = startIndex + offset
        return (UInt32(self[idx]) << 24)
            | (UInt32(self[idx + 1]) << 16)
            | (UInt32(self[idx + 2]) << 8)
            | UInt32(self[idx + 3])
    }

    func readInt32BE(at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32BE(at: offset))
    }
}
