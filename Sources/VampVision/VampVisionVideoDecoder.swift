import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import TransportWebRTC
import VideoToolbox
import os

/// Hardware-backed H.264/HEVC decoder for `VampVision` spatial app windows.
/// Converts incoming `VideoFrameData` packets into `CGImage` frames for SwiftUI presentation.
final class VampVisionVideoDecoder: @unchecked Sendable {
    private static let maxDecodeDimension: Int32 = 8192

    private let lock = NSLock()
    private let decodeQueue = DispatchQueue(label: "com.mesutcy.remotedesktop.vision.video-decode", qos: .userInteractive)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.vision", category: "VideoDecoder")

    private var decompressionSession: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var lastParameterSets: Data?
    private var lastCodec: VideoFrameData.VideoCodec?
    private var decodeGeneration: UInt64 = 0
    private var lastKeyframeRequestAt: TimeInterval = 0

    var onDecodedImage: (@Sendable (CGImage, Int, Int) -> Void)?
    var onNeedsKeyframe: (@Sendable () -> Void)?

    deinit {
        invalidateSession()
    }

    func decodeAsync(_ frame: VideoFrameData) {
        let generation = lock.withLock { decodeGeneration }
        decodeQueue.async { [weak self] in
            guard let self else { return }
            let isCurrent = self.lock.withLock { self.decodeGeneration == generation }
            guard isCurrent else { return }
            self.decode(frame)
        }
    }

    func reset() {
        lock.withLock {
            decodeGeneration &+= 1
        }
        decodeQueue.async { [weak self] in
            self?.invalidateSession()
        }
    }

    // MARK: - Decode Pipeline

    private func decode(_ frame: VideoFrameData) {
        if frame.isKeyframe, let paramSets = frame.parameterSets, !paramSets.isEmpty {
            let needsRebuild = lock.withLock {
                decompressionSession == nil || lastParameterSets != paramSets || lastCodec != frame.codec
            }
            if needsRebuild {
                guard configureSession(codec: frame.codec, parameterSets: paramSets) else {
                    requestKeyframeDebounced()
                    return
                }
            }
        }

        let (session, formatDesc) = lock.withLock { (decompressionSession, formatDescription) }
        guard let session, let formatDesc else {
            if !frame.isKeyframe {
                requestKeyframeDebounced()
            }
            return
        }

        guard let sampleBuffer = makeSampleBuffer(from: frame, formatDescription: formatDesc) else {
            if !frame.isKeyframe {
                requestKeyframeDebounced()
            }
            return
        }

        var flagsOut: VTDecodeInfoFlags = []
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: &flagsOut
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            guard status == noErr, let imageBuffer else {
                if !frame.isKeyframe {
                    self.requestKeyframeDebounced()
                }
                return
            }
            let width = CVPixelBufferGetWidth(imageBuffer)
            let height = CVPixelBufferGetHeight(imageBuffer)
            let ciImage = CIImage(cvPixelBuffer: imageBuffer)
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            guard let cgImage = self.ciContext.createCGImage(ciImage, from: bounds) else {
                return
            }
            self.onDecodedImage?(cgImage, width, height)
        }

        if status != noErr {
            logger.debug("VideoToolbox decode failed (status=\(status))")
            if !frame.isKeyframe {
                requestKeyframeDebounced()
            }
        }
    }

    private func configureSession(codec: VideoFrameData.VideoCodec, parameterSets: Data) -> Bool {
        invalidateSession()

        let nalUnits = extractAnnexBNALUnits(from: parameterSets)
        guard !nalUnits.isEmpty else { return false }

        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus
        switch codec {
        case .h264:
            status = createH264FormatDescription(nalUnits: nalUnits, out: &formatDesc)
        case .hevc:
            status = createHEVCFormatDescription(nalUnits: nalUnits, out: &formatDesc)
        case .av1:
            return false
        }

        guard status == noErr, let formatDesc else {
            logger.error("Failed to create CMVideoFormatDescription (status=\(status))")
            return false
        }

        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        guard dims.width > 0, dims.height > 0,
              dims.width <= Self.maxDecodeDimension,
              dims.height <= Self.maxDecodeDimension else {
            return false
        }

        let destinationAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var session: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: destinationAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )

        guard createStatus == noErr, let session else {
            logger.error("Failed to create VTDecompressionSession (status=\(createStatus))")
            return false
        }

        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        lock.withLock {
            decompressionSession = session
            formatDescription = formatDesc
            lastParameterSets = parameterSets
            lastCodec = codec
        }
        return true
    }

    private func invalidateSession() {
        let existing: VTDecompressionSession? = lock.withLock {
            let s = decompressionSession
            decompressionSession = nil
            formatDescription = nil
            lastParameterSets = nil
            lastCodec = nil
            return s
        }
        if let existing {
            VTDecompressionSessionWaitForAsynchronousFrames(existing)
            VTDecompressionSessionInvalidate(existing)
        }
    }

    private func requestKeyframeDebounced() {
        let now = Date().timeIntervalSinceReferenceDate
        let shouldFire = lock.withLock { () -> Bool in
            guard now - lastKeyframeRequestAt >= 0.5 else { return false }
            lastKeyframeRequestAt = now
            return true
        }
        if shouldFire {
            onNeedsKeyframe?()
        }
    }

    // MARK: - Format Description & Sample Buffer Helpers

    private func createH264FormatDescription(
        nalUnits: [Data],
        out: UnsafeMutablePointer<CMVideoFormatDescription?>
    ) -> OSStatus {
        let spsAndPps = nalUnits.filter { unit in
            guard let first = unit.first else { return false }
            let nalType = first & 0x1F
            return nalType == 7 || nalType == 8
        }
        guard spsAndPps.count >= 2 else { return kCMFormatDescriptionError_InvalidParameter }
        return withParameterSetPointers(spsAndPps) { pointers, sizes in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: out
            )
        }
    }

    private func createHEVCFormatDescription(
        nalUnits: [Data],
        out: UnsafeMutablePointer<CMVideoFormatDescription?>
    ) -> OSStatus {
        let sets = nalUnits.filter { unit in
            guard let first = unit.first else { return false }
            let nalType = (first >> 1) & 0x3F
            return nalType == 32 || nalType == 33 || nalType == 34
        }
        guard sets.count >= 3 else { return kCMFormatDescriptionError_InvalidParameter }
        return withParameterSetPointers(sets) { pointers, sizes in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: out
            )
        }
    }

    private func withParameterSetPointers<R>(
        _ sets: [Data],
        body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        var allocations: [UnsafeMutablePointer<UInt8>] = []
        allocations.reserveCapacity(sets.count)
        defer { allocations.forEach { $0.deallocate() } }

        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        for data in sets {
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, data.count))
            data.copyBytes(to: buffer, count: data.count)
            allocations.append(buffer)
            pointers.append(UnsafePointer(buffer))
            sizes.append(data.count)
        }
        return body(pointers, sizes)
    }

    private func makeSampleBuffer(
        from frame: VideoFrameData,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        let avccData = annexBToAVCC(frame.data)
        guard !avccData.isEmpty else { return nil }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avccData.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccData.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = avccData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avccData.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: frame.presentationTimestamp, preferredTimescale: 90_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avccData.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr else { return nil }
        return sampleBuffer
    }

    private func extractAnnexBNALUnits(from data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        var units: [Data] = []
        var index = 0

        func startCodeLength(at offset: Int) -> Int {
            if offset + 3 < count && bytes[offset] == 0 && bytes[offset + 1] == 0
                && bytes[offset + 2] == 0 && bytes[offset + 3] == 1 {
                return 4
            }
            if offset + 2 < count && bytes[offset] == 0 && bytes[offset + 1] == 0
                && bytes[offset + 2] == 1 {
                return 3
            }
            return 0
        }

        while index < count {
            let scLen = startCodeLength(at: index)
            if scLen == 0 {
                index += 1
                continue
            }
            let nalStart = index + scLen
            var next = nalStart
            while next < count && startCodeLength(at: next) == 0 {
                next += 1
            }
            if next > nalStart {
                units.append(Data(bytes[nalStart..<next]))
            }
            index = next
        }
        return units
    }

    private func annexBToAVCC(_ data: Data) -> Data {
        let units = extractAnnexBNALUnits(from: data)
        if units.isEmpty {
            return data
        }
        var output = Data()
        for unit in units {
            var bigLen = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &bigLen) { output.append(contentsOf: $0) }
            output.append(unit)
        }
        return output
    }
}
