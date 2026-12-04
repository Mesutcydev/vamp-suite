import CoreGraphics
import Foundation
import ImageIO
import zlib

public enum RFBDecoderError: LocalizedError, Equatable, Sendable {
    case invalidDimensions(width: Int, height: Int)
    case rectOutOfBounds(x: Int, y: Int, width: Int, height: Int, fbWidth: Int, fbHeight: Int)
    case truncatedData
    case zlibInitFailed(Int32)
    case zlibInflateFailed(Int32)
    case decompressionLimitExceeded
    case oversizedPayload(Int)
    case unsupportedZRLEPaletteIndex
    case unsupportedEncoding(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions(let w, let h):
            return "Invalid remote desktop dimensions (\(w)x\(h))."
        case .rectOutOfBounds(let x, let y, let w, let h, let fw, let fh):
            return "Remote screen update (\(x),\(y) \(w)x\(h)) exceeded framebuffer (\(fw)x\(fh))."
        case .truncatedData:
            return "Incomplete screen update data received from the Mac."
        case .zlibInitFailed(let code):
            return "Screen compression decoder failed to start (zlib \(code))."
        case .zlibInflateFailed(let code):
            return "Screen compression stream error (zlib \(code))."
        case .decompressionLimitExceeded:
            return "Remote screen update exceeded safe decompression limits."
        case .oversizedPayload(let bytes):
            return "Remote screen update payload (\(bytes) bytes) exceeded safe size limits."
        case .unsupportedZRLEPaletteIndex:
            return "Invalid compressed tile data from the Mac."
        case .unsupportedEncoding(let enc):
            return "Unsupported screen encoding (\(enc))."
        }
    }
}

/// Persistent zlib inflater for RFB Zlib (`6`) and ZRLE (`16`) encodings.
/// Per RFC 6143, each encoding keeps a single zlib stream open across rectangles
/// for the lifetime of the RFB session.
public final class RFBZlibInflater {
    private var stream = z_stream()
    private var initialized = false

    public init() throws {
        let status = inflateInit_(
            &stream,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw RFBDecoderError.zlibInitFailed(status)
        }
        initialized = true
    }

    deinit {
        if initialized {
            inflateEnd(&stream)
        }
    }

    /// Inflates a chunk from the persistent zlib stream with a strict `maxOutputBytes` cap
    /// to prevent zlib-bomb memory exhaustion from hostile or corrupted servers.
    public func inflateChunk(
        _ compressed: Data,
        expectedOutputBytes: Int = 65_536,
        maxOutputBytes: Int = 64 * 1024 * 1024
    ) throws -> Data {
        guard !compressed.isEmpty else { return Data() }
        guard maxOutputBytes > 0 else { throw RFBDecoderError.decompressionLimitExceeded }
        var output = Data()
        output.reserveCapacity(min(max(expectedOutputBytes, compressed.count * 2), min(maxOutputBytes, 4 * 1024 * 1024)))
        let scratchSize = 32_768
        var scratch = [UInt8](repeating: 0, count: scratchSize)
        var exceededLimit = false

        let status: Int32 = compressed.withUnsafeBytes { rawIn in
            guard let base = rawIn.bindMemory(to: Bytef.self).baseAddress else { return Z_OK }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(compressed.count)

            while true {
                var stepStatus: Int32 = Z_OK
                let bytesOut: Int = scratch.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                    stream.next_out = outBase
                    stream.avail_out = uInt(scratchSize)
                    stepStatus = inflate(&stream, Z_SYNC_FLUSH)
                    return scratchSize - Int(stream.avail_out)
                }

                if bytesOut > 0 {
                    if output.count + bytesOut > maxOutputBytes {
                        exceededLimit = true
                        return Z_MEM_ERROR
                    }
                    output.append(contentsOf: scratch[0..<bytesOut])
                }

                if stepStatus == Z_BUF_ERROR && stream.avail_in == 0 {
                    return Z_OK
                }
                if stepStatus == Z_STREAM_END {
                    return Z_OK
                }
                if stepStatus != Z_OK {
                    return stepStatus
                }
                if stream.avail_in == 0 && bytesOut < scratchSize {
                    return Z_OK
                }
            }
        }

        if exceededLimit {
            throw RFBDecoderError.decompressionLimitExceeded
        }
        guard status == Z_OK else {
            throw RFBDecoderError.zlibInflateFailed(status)
        }
        return output
    }
}

/// In-memory 32-bit BGRA framebuffer with Raw, CopyRect, Zlib, and ZRLE (RFC 6143 §7.7.6) decoders.
public final class RFBFramebuffer {
    /// Maximum allowed desktop dimension to prevent runaway allocations from malformed servers.
    public static let maxDimension = 16_384

    public private(set) var width: Int
    public private(set) var height: Int
    /// Tightly packed 32-bit BGRX pixels (`width * height * 4` bytes, row stride `width * 4`).
    public private(set) var pixels: [UInt8]

    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    public init(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= Self.maxDimension, height <= Self.maxDimension else {
            throw RFBDecoderError.invalidDimensions(width: width, height: height)
        }
        self.width = width
        self.height = height
        self.pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    public func resize(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= Self.maxDimension, height <= Self.maxDimension else {
            throw RFBDecoderError.invalidDimensions(width: width, height: height)
        }
        self.width = width
        self.height = height
        self.pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    /// Applies a 32-bit BGRX Raw rectangle into the framebuffer.
    public func applyRaw(x: Int, y: Int, rectWidth: Int, rectHeight: Int, data: Data) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        let rowBytes = rectWidth * 4
        let needed = rowBytes * rectHeight
        guard data.count >= needed else { throw RFBDecoderError.truncatedData }

        let fbStride = width * 4
        data.withUnsafeBytes { rawSrc in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return }
            pixels.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                for row in 0..<rectHeight {
                    let dstOffset = (y + row) * fbStride + x * 4
                    let srcOffset = row * rowBytes
                    memcpy(dstBase + dstOffset, srcBase + srcOffset, rowBytes)
                }
            }
        }
    }

    /// Applies a CopyRect rectangle with full overlap safety.
    public func applyCopyRect(srcX: Int, srcY: Int, dstX: Int, dstY: Int, rectWidth: Int, rectHeight: Int) throws {
        try validateRect(x: srcX, y: srcY, rectWidth: rectWidth, rectHeight: rectHeight)
        try validateRect(x: dstX, y: dstY, rectWidth: rectWidth, rectHeight: rectHeight)
        let rowBytes = rectWidth * 4
        let fbStride = width * 4

        pixels.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            if dstY > srcY {
                // Copy bottom-to-top to avoid overwriting unread source rows.
                for row in stride(from: rectHeight - 1, through: 0, by: -1) {
                    let srcOff = (srcY + row) * fbStride + srcX * 4
                    let dstOff = (dstY + row) * fbStride + dstX * 4
                    memmove(base + dstOff, base + srcOff, rowBytes)
                }
            } else {
                for row in 0..<rectHeight {
                    let srcOff = (srcY + row) * fbStride + srcX * 4
                    let dstOff = (dstY + row) * fbStride + dstX * 4
                    memmove(base + dstOff, base + srcOff, rowBytes)
                }
            }
        }
    }

    /// Decodes an already-inflated ZRLE tile stream (RFC 6143 §7.7.6) for 32-bit BGRX (`CPIXEL` = 3 bytes).
    public func applyZRLE(
        x: Int,
        y: Int,
        rectWidth: Int,
        rectHeight: Int,
        inflatedData: Data,
        cPixelLength: Int = 3
    ) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        guard cPixelLength == 3 || cPixelLength == 4 else {
            throw RFBDecoderError.truncatedData
        }

        var cursor = 0
        let bytes = Array(inflatedData)
        let total = bytes.count
        let fbStride = width * 4

        @inline(__always)
        func readByte() throws -> UInt8 {
            guard cursor < total else { throw RFBDecoderError.truncatedData }
            let b = bytes[cursor]
            cursor += 1
            return b
        }

        @inline(__always)
        func readCPixel() throws -> (UInt8, UInt8, UInt8) {
            guard cursor + cPixelLength <= total else { throw RFBDecoderError.truncatedData }
            let b = bytes[cursor]
            let g = bytes[cursor + 1]
            let r = bytes[cursor + 2]
            cursor += cPixelLength
            return (b, g, r)
        }

        @inline(__always)
        func readRunLength() throws -> Int {
            var length = 1
            while true {
                let b = try readByte()
                length += Int(b)
                if b != 255 { break }
            }
            return length
        }

        var tileY = y
        let rectEndY = y + rectHeight
        let rectEndX = x + rectWidth

        while tileY < rectEndY {
            let tileH = min(64, rectEndY - tileY)
            var tileX = x

            while tileX < rectEndX {
                let tileW = min(64, rectEndX - tileX)
                let tilePixelCount = tileW * tileH
                let subencoding = try readByte()

                if subencoding == 0 {
                    // Raw tile
                    for row in 0..<tileH {
                        var dst = (tileY + row) * fbStride + tileX * 4
                        for _ in 0..<tileW {
                            let (b, g, r) = try readCPixel()
                            pixels[dst] = b
                            pixels[dst + 1] = g
                            pixels[dst + 2] = r
                            pixels[dst + 3] = 255
                            dst += 4
                        }
                    }
                } else if subencoding == 1 {
                    // Solid tile
                    let (b, g, r) = try readCPixel()
                    for row in 0..<tileH {
                        var dst = (tileY + row) * fbStride + tileX * 4
                        for _ in 0..<tileW {
                            pixels[dst] = b
                            pixels[dst + 1] = g
                            pixels[dst + 2] = r
                            pixels[dst + 3] = 255
                            dst += 4
                        }
                    }
                } else if subencoding >= 2 && subencoding <= 16 {
                    // Packed palette
                    let paletteSize = Int(subencoding)
                    var palette = [(UInt8, UInt8, UInt8)]()
                    palette.reserveCapacity(paletteSize)
                    for _ in 0..<paletteSize {
                        palette.append(try readCPixel())
                    }
                    let bitsPerIndex: Int
                    let mask: UInt8
                    if paletteSize == 2 {
                        bitsPerIndex = 1; mask = 0x01
                    } else if paletteSize <= 4 {
                        bitsPerIndex = 2; mask = 0x03
                    } else {
                        bitsPerIndex = 4; mask = 0x0F
                    }

                    for row in 0..<tileH {
                        var dst = (tileY + row) * fbStride + tileX * 4
                        var currentByte: UInt8 = 0
                        var bitsRemaining = 0
                        for _ in 0..<tileW {
                            if bitsRemaining == 0 {
                                currentByte = try readByte()
                                bitsRemaining = 8
                            }
                            bitsRemaining -= bitsPerIndex
                            let idx = Int((currentByte >> bitsRemaining) & mask)
                            guard idx < paletteSize else {
                                throw RFBDecoderError.unsupportedZRLEPaletteIndex
                            }
                            let (b, g, r) = palette[idx]
                            pixels[dst] = b
                            pixels[dst + 1] = g
                            pixels[dst + 2] = r
                            pixels[dst + 3] = 255
                            dst += 4
                        }
                    }
                } else if subencoding == 128 {
                    // Plain RLE
                    var remaining = tilePixelCount
                    var pxIndex = 0
                    while remaining > 0 {
                        let (b, g, r) = try readCPixel()
                        let run = min(try readRunLength(), remaining)
                        remaining -= run
                        for _ in 0..<run {
                            let row = pxIndex / tileW
                            let col = pxIndex % tileW
                            let dst = (tileY + row) * fbStride + (tileX + col) * 4
                            pixels[dst] = b
                            pixels[dst + 1] = g
                            pixels[dst + 2] = r
                            pixels[dst + 3] = 255
                            pxIndex += 1
                        }
                    }
                } else if subencoding >= 130 {
                    // Palette RLE
                    let paletteSize = Int(subencoding - 128)
                    var palette = [(UInt8, UInt8, UInt8)]()
                    palette.reserveCapacity(paletteSize)
                    for _ in 0..<paletteSize {
                        palette.append(try readCPixel())
                    }
                    var remaining = tilePixelCount
                    var pxIndex = 0
                    while remaining > 0 {
                        let indexByte = try readByte()
                        let idx = Int(indexByte & 0x7F)
                        guard idx < paletteSize else {
                            throw RFBDecoderError.unsupportedZRLEPaletteIndex
                        }
                        let run: Int
                        if (indexByte & 0x80) != 0 {
                            run = min(try readRunLength(), remaining)
                        } else {
                            run = 1
                        }
                        let (b, g, r) = palette[idx]
                        remaining -= run
                        for _ in 0..<run {
                            let row = pxIndex / tileW
                            let col = pxIndex % tileW
                            let dst = (tileY + row) * fbStride + (tileX + col) * 4
                            pixels[dst] = b
                            pixels[dst + 1] = g
                            pixels[dst + 2] = r
                            pixels[dst + 3] = 255
                            pxIndex += 1
                        }
                    }
                } else {
                    // Subencodings 17..127 and 129 are unused/invalid in RFC 6143.
                    throw RFBDecoderError.unsupportedZRLEPaletteIndex
                }

                tileX += 64
            }
            tileY += 64
        }
    }

    /// Fills a rectangle with a single RGB color (used by Tight FillCompression).
    public func fillRect(x: Int, y: Int, rectWidth: Int, rectHeight: Int, r: UInt8, g: UInt8, b: UInt8) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        let fbStride = width * 4
        for row in 0..<rectHeight {
            var dst = (y + row) * fbStride + x * 4
            for _ in 0..<rectWidth {
                pixels[dst] = b
                pixels[dst + 1] = g
                pixels[dst + 2] = r
                pixels[dst + 3] = 255
                dst += 4
            }
        }
    }

    /// Writes tightly packed 24-bit RGB pixels (`R, G, B`) into the BGRX framebuffer (Tight CopyFilter).
    public func applyRGB24(x: Int, y: Int, rectWidth: Int, rectHeight: Int, rgbData: Data) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        let needed = rectWidth * rectHeight * 3
        guard rgbData.count >= needed else { throw RFBDecoderError.truncatedData }
        let bytes = Array(rgbData)
        let fbStride = width * 4
        var src = 0
        for row in 0..<rectHeight {
            var dst = (y + row) * fbStride + x * 4
            for _ in 0..<rectWidth {
                pixels[dst] = bytes[src + 2]     // B
                pixels[dst + 1] = bytes[src + 1] // G
                pixels[dst + 2] = bytes[src]     // R
                pixels[dst + 3] = 255
                src += 3
                dst += 4
            }
        }
    }

    /// Writes a Tight PaletteFilter rectangle (1-bit packed for <=2 colors, 8-bit indices otherwise).
    public func applyTightPalette(
        x: Int,
        y: Int,
        rectWidth: Int,
        rectHeight: Int,
        numColors: Int,
        paletteRGB: Data,
        indices: Data
    ) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        guard numColors >= 1, paletteRGB.count >= numColors * 3 else {
            throw RFBDecoderError.truncatedData
        }
        let pal = Array(paletteRGB)
        let idxBytes = Array(indices)
        let fbStride = width * 4

        if numColors <= 2 {
            let rowBytes = (rectWidth + 7) / 8
            guard idxBytes.count >= rowBytes * rectHeight else { throw RFBDecoderError.truncatedData }
            for row in 0..<rectHeight {
                var dst = (y + row) * fbStride + x * 4
                let rowOff = row * rowBytes
                for col in 0..<rectWidth {
                    let bit = Int((idxBytes[rowOff + (col / 8)] >> (7 - (col % 8))) & 1)
                    let pOff = min(bit, numColors - 1) * 3
                    pixels[dst] = pal[pOff + 2]
                    pixels[dst + 1] = pal[pOff + 1]
                    pixels[dst + 2] = pal[pOff]
                    pixels[dst + 3] = 255
                    dst += 4
                }
            }
        } else {
            guard idxBytes.count >= rectWidth * rectHeight else { throw RFBDecoderError.truncatedData }
            var src = 0
            for row in 0..<rectHeight {
                var dst = (y + row) * fbStride + x * 4
                for _ in 0..<rectWidth {
                    let colorIdx = Int(idxBytes[src])
                    guard colorIdx < numColors else { throw RFBDecoderError.unsupportedZRLEPaletteIndex }
                    let pOff = colorIdx * 3
                    pixels[dst] = pal[pOff + 2]
                    pixels[dst + 1] = pal[pOff + 1]
                    pixels[dst + 2] = pal[pOff]
                    pixels[dst + 3] = 255
                    src += 1
                    dst += 4
                }
            }
        }
    }

    /// Writes a Tight GradientFilter rectangle (per-channel left + up - upLeft predictor).
    public func applyTightGradient(x: Int, y: Int, rectWidth: Int, rectHeight: Int, deltasRGB: Data) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        guard deltasRGB.count >= rectWidth * rectHeight * 3 else { throw RFBDecoderError.truncatedData }
        let srcBytes = Array(deltasRGB)
        let fbStride = width * 4
        var prevRow = [Int](repeating: 0, count: rectWidth * 3)
        var curRow = [Int](repeating: 0, count: rectWidth * 3)
        var src = 0

        for row in 0..<rectHeight {
            var dst = (y + row) * fbStride + x * 4
            for col in 0..<rectWidth {
                let cOff = col * 3
                var rgb = (0, 0, 0)
                for ch in 0..<3 {
                    let left = col > 0 ? curRow[cOff - 3 + ch] : 0
                    let up = row > 0 ? prevRow[cOff + ch] : 0
                    let upLeft = (row > 0 && col > 0) ? prevRow[cOff - 3 + ch] : 0
                    let pred = min(max(left + up - upLeft, 0), 255)
                    let val = (pred + Int(srcBytes[src])) & 0xFF
                    curRow[cOff + ch] = val
                    src += 1
                    if ch == 0 { rgb.0 = val }
                    else if ch == 1 { rgb.1 = val }
                    else { rgb.2 = val }
                }
                pixels[dst] = UInt8(rgb.2)     // B
                pixels[dst + 1] = UInt8(rgb.1) // G
                pixels[dst + 2] = UInt8(rgb.0) // R
                pixels[dst + 3] = 255
                dst += 4
            }
            swap(&prevRow, &curRow)
        }
    }

    /// Decodes a JPEG payload (Tight JpegCompression) via hardware-accelerated ImageIO into the framebuffer.
    public func applyJPEG(x: Int, y: Int, rectWidth: Int, rectHeight: Int, jpegData: Data) throws {
        try validateRect(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight)
        guard rectWidth > 0, rectHeight > 0 else { return }
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw RFBDecoderError.truncatedData
        }
        var decoded = [UInt8](repeating: 0, count: rectWidth * rectHeight * 4)
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        )
        let drawn: Bool = decoded.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: rectWidth,
                    height: rectHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: rectWidth * 4,
                    space: Self.colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: rectWidth, height: rectHeight))
            return true
        }
        guard drawn else { throw RFBDecoderError.truncatedData }
        try applyRaw(x: x, y: y, rectWidth: rectWidth, rectHeight: rectHeight, data: Data(decoded))
    }

    /// Creates an immutable CoreGraphics snapshot of the current framebuffer (or a cropped display rect).
    public func makeCGImage(cropRect: CGRect? = nil) -> CGImage? {
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        )
        guard let full = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: Self.colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }

        if let cropRect {
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let clamped = cropRect.intersection(bounds).integral
            if clamped.width > 0 && clamped.height > 0 && clamped != bounds {
                return full.cropping(to: clamped) ?? full
            }
        }
        return full
    }

    private func validateRect(x: Int, y: Int, rectWidth: Int, rectHeight: Int) throws {
        guard x >= 0, y >= 0, rectWidth >= 0, rectHeight >= 0,
              x + rectWidth <= width, y + rectHeight <= height else {
            throw RFBDecoderError.rectOutOfBounds(
                x: x,
                y: y,
                width: rectWidth,
                height: rectHeight,
                fbWidth: width,
                fbHeight: height
            )
        }
    }
}
