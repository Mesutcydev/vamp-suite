import CoreGraphics
import Foundation
import ImageIO

/// Stateful RFB Tight (`7`) rectangle decoder supporting Fill, hardware-accelerated JPEG,
/// CopyFilter, PaletteFilter (1-bit & 8-bit), and GradientFilter with 4 persistent zlib streams.
public final class RFBTightDecoder {
    private var streams: [RFBZlibInflater]

    public init() throws {
        self.streams = [
            try RFBZlibInflater(),
            try RFBZlibInflater(),
            try RFBZlibInflater(),
            try RFBZlibInflater()
        ]
    }

    public func resetStream(_ index: Int) throws {
        guard (0..<4).contains(index) else { return }
        streams[index] = try RFBZlibInflater()
    }

    /// Reads a 1-to-3-byte Tight compact length from `readExact`, returning both length and exact bytes read.
    public static func readCompactLengthWithByteCount(
        readExact: @Sendable (Int) async throws -> Data
    ) async throws -> (length: Int, bytesRead: Int) {
        let b0 = Int(try await readExact(1)[0])
        var len = b0 & 0x7F
        var bytesRead = 1
        if (b0 & 0x80) != 0 {
            let b1 = Int(try await readExact(1)[0])
            len |= (b1 & 0x7F) << 7
            bytesRead = 2
            if (b1 & 0x80) != 0 {
                let b2 = Int(try await readExact(1)[0])
                len |= b2 << 14
                bytesRead = 3
            }
        }
        return (len, bytesRead)
    }

    /// Reads a 1-to-3-byte Tight compact length from `readExact`.
    public static func readCompactLength(
        readExact: @Sendable (Int) async throws -> Data
    ) async throws -> Int {
        try await readCompactLengthWithByteCount(readExact: readExact).length
    }

    /// Maximum compressed payload accepted for a single Tight rectangle (16 MiB).
    public static let maxCompressedBytes = 16 * 1024 * 1024

    /// Internal actor-safe helpers so `RFBDecodeWorker` can decode Tight rectangles
    /// without crossing actor isolation into a non-isolated `async` method.
    func resetStreams(controlByte: UInt8) throws {
        for i in 0..<4 where (controlByte & (1 << i)) != 0 {
            try resetStream(i)
        }
    }

    func inflateStream(_ streamID: Int, compressed: Data, expectedOutputBytes: Int) throws -> Data {
        try streams[streamID].inflateChunk(
            compressed,
            expectedOutputBytes: expectedOutputBytes,
            maxOutputBytes: expectedOutputBytes + 64
        )
    }

    /// Decodes a Tight (`7`) rectangle from an async byte source directly into `framebuffer`.
    /// Returns the number of wire bytes consumed.
    public func decodeRectangle(
        x: Int,
        y: Int,
        rectWidth: Int,
        rectHeight: Int,
        into framebuffer: RFBFramebuffer,
        readExact: @Sendable (Int) async throws -> Data
    ) async throws -> Int {
        guard x >= 0, y >= 0, rectWidth >= 0, rectHeight >= 0,
              rectWidth <= framebuffer.width - x, rectHeight <= framebuffer.height - y else {
            throw RFBDecoderError.rectOutOfBounds(
                x: x, y: y, width: rectWidth, height: rectHeight,
                fbWidth: framebuffer.width, fbHeight: framebuffer.height
            )
        }
        let ctrl = try await readExact(1)[0]
        var wireBytes = 1

        // Bits 0..3 reset the corresponding persistent zlib streams before use.
        for i in 0..<4 where (ctrl & (1 << i)) != 0 {
            try resetStream(i)
        }

        let topType = ctrl & 0xF0

        if topType == 0x80 {
            // FillCompression: single 3-byte TPIXEL (R, G, B)
            let rgb = try await readExact(3)
            wireBytes += 3
            try framebuffer.fillRect(
                x: x,
                y: y,
                rectWidth: rectWidth,
                rectHeight: rectHeight,
                r: rgb[0],
                g: rgb[1],
                b: rgb[2]
            )
            return wireBytes
        }

        if topType == 0x90 {
            // JpegCompression: compact length + JPEG payload
            let (jpegLen, lenBytes) = try await Self.readCompactLengthWithByteCount(readExact: readExact)
            wireBytes += lenBytes
            guard jpegLen > 0 && jpegLen <= Self.maxCompressedBytes else {
                throw RFBDecoderError.oversizedPayload(jpegLen)
            }
            let jpegData = try await readExact(jpegLen)
            wireBytes += jpegLen
            try framebuffer.applyJPEG(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight, jpegData: jpegData)
            return wireBytes
        }

        guard (ctrl & 0x80) == 0 else {
            throw RFBDecoderError.unsupportedEncoding(RFBEncoding.tight.rawValue)
        }

        // BasicCompression (bit 7 == 0)
        let streamID = Int((ctrl >> 4) & 0x03)
        let hasFilter = (ctrl & 0x40) != 0
        let filterID: UInt8
        if hasFilter {
            filterID = try await readExact(1)[0]
            wireBytes += 1
        } else {
            filterID = 0 // CopyFilter
        }

        let pixelCount = rectWidth * rectHeight

        switch filterID {
        case 0: // CopyFilter (3 bytes R,G,B per pixel)
            let rawSize = pixelCount * 3
            let payload: Data
            if rawSize < 12 {
                payload = try await readExact(rawSize)
                wireBytes += rawSize
            } else {
                let (compLen, lenBytes) = try await Self.readCompactLengthWithByteCount(readExact: readExact)
                wireBytes += lenBytes
                guard compLen <= Self.maxCompressedBytes else { throw RFBDecoderError.oversizedPayload(compLen) }
                let compressed = try await readExact(compLen)
                wireBytes += compLen
                payload = try streams[streamID].inflateChunk(
                    compressed,
                    expectedOutputBytes: rawSize,
                    maxOutputBytes: rawSize + 64
                )
            }
            try framebuffer.applyRGB24(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight, rgbData: payload)

        case 1: // PaletteFilter
            let numColorsMinusOne = Int(try await readExact(1)[0])
            let numColors = numColorsMinusOne + 1
            let paletteData = try await readExact(numColors * 3)
            wireBytes += 1 + numColors * 3

            let rowBytes = numColors <= 2 ? ((rectWidth + 7) / 8) : rectWidth
            let rawSize = rowBytes * rectHeight
            let indices: Data
            if rawSize < 12 {
                indices = try await readExact(rawSize)
                wireBytes += rawSize
            } else {
                let (compLen, lenBytes) = try await Self.readCompactLengthWithByteCount(readExact: readExact)
                wireBytes += lenBytes
                guard compLen <= Self.maxCompressedBytes else { throw RFBDecoderError.oversizedPayload(compLen) }
                let compressed = try await readExact(compLen)
                wireBytes += compLen
                indices = try streams[streamID].inflateChunk(
                    compressed,
                    expectedOutputBytes: rawSize,
                    maxOutputBytes: rawSize + 64
                )
            }
            try framebuffer.applyTightPalette(
                x: x,
                y: y,
                rectWidth: rectWidth,
                rectHeight: rectHeight,
                numColors: numColors,
                paletteRGB: paletteData,
                indices: indices
            )

        case 2: // GradientFilter
            let rawSize = pixelCount * 3
            let payload: Data
            if rawSize < 12 {
                payload = try await readExact(rawSize)
                wireBytes += rawSize
            } else {
                let (compLen, lenBytes) = try await Self.readCompactLengthWithByteCount(readExact: readExact)
                wireBytes += lenBytes
                guard compLen <= Self.maxCompressedBytes else { throw RFBDecoderError.oversizedPayload(compLen) }
                let compressed = try await readExact(compLen)
                wireBytes += compLen
                payload = try streams[streamID].inflateChunk(
                    compressed,
                    expectedOutputBytes: rawSize,
                    maxOutputBytes: rawSize + 64
                )
            }
            try framebuffer.applyTightGradient(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight, deltasRGB: payload)

        default:
            throw RFBDecoderError.unsupportedEncoding(RFBEncoding.tight.rawValue)
        }

        return wireBytes
    }
}

/// Decodes RFB `Cursor` (`-239`) and `CursorWithAlpha` (`-314`) payloads into crisp alpha `CGImage`s.
public enum RFBCursorDecoder {
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    /// Builds an RGBA `CGImage` from `Cursor` (`-239`) BGRX pixel data + 1-bit transparency bitmask.
    public static func makeCursorImage(width: Int, height: Int, bgrxPixels: Data, bitmask: Data) -> CGImage? {
        guard width > 0, height > 0, width <= 256, height <= 256 else { return nil }
        let maskRowBytes = (width + 7) / 8
        guard bgrxPixels.count >= width * height * 4, bitmask.count >= maskRowBytes * height else { return nil }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        bgrxPixels.withUnsafeBytes { rawPix in
            guard let pixBase = rawPix.bindMemory(to: UInt8.self).baseAddress else { return }
            bitmask.withUnsafeBytes { rawMask in
                guard let maskBase = rawMask.bindMemory(to: UInt8.self).baseAddress else { return }
                rgba.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for row in 0..<height {
                        for col in 0..<width {
                            let maskByte = maskBase[row * maskRowBytes + (col / 8)]
                            let visible = (maskByte & (0x80 >> (col % 8))) != 0
                            let idx = (row * width + col) * 4
                            if visible {
                                dstBase[idx] = pixBase[idx + 2]     // R
                                dstBase[idx + 1] = pixBase[idx + 1] // G
                                dstBase[idx + 2] = pixBase[idx]     // B
                                dstBase[idx + 3] = 255              // A
                            }
                        }
                    }
                }
            }
        }
        return makeRGBAImage(width: width, height: height, bytes: Data(rgba), premultiplied: true)
    }

    /// Builds an RGBA `CGImage` from `CursorWithAlpha` (`-314`, encoding 0 = premultiplied RGBA).
    public static func makeAlphaCursorImage(width: Int, height: Int, premultipliedRGBA: Data) -> CGImage? {
        guard width > 0, height > 0, width <= 256, height <= 256,
              premultipliedRGBA.count >= width * height * 4 else { return nil }
        return makeRGBAImage(width: width, height: height, bytes: premultipliedRGBA, premultiplied: true)
    }

    private static func makeRGBAImage(width: Int, height: Int, bytes: Data, premultiplied: Bool) -> CGImage? {
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let alpha: CGImageAlphaInfo = premultiplied ? .premultipliedLast : .last
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | alpha.rawValue)
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
