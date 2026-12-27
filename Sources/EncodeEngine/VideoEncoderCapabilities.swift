import CoreMedia
import Foundation
import VideoToolbox

/// Host-side probe for what this machine's video encoder can actually do.
public enum VideoEncoderCapabilities {
    /// FourCC for AV1 (`'av01'`), kept explicit for SDK portability.
    public static let av1CodecType: CMVideoCodecType = 0x6176_3031

    /// `true` when a hardware HEVC encoder is available on this machine.
    ///
    /// Probed once and cached. The host advertises HEVC support based on this so it
    /// never negotiates HEVC into a slow software-encode path — or a session that
    /// can't be created at all — on Macs without a hardware HEVC encoder. This mirrors
    /// the client's `VTIsHardwareDecodeSupported` decode-side gate.
    public static let supportsHardwareHEVCEncode: Bool = detectHardwareEncoder(codecType: kCMVideoCodecType_HEVC)

    /// `true` when a hardware HEVC Main10 (10-bit / HDR10) encoder session can be configured.
    public static let supportsHardwareHEVCMain10Encode: Bool =
        supportsHardwareHEVCEncode && probeHEVCProfile("HEVC_Main10_AutoLevel", bitDepth: 10)

    /// `true` when a hardware HEVC 4:4:4 (chroma-preserving text-sharpness) encoder session can be configured.
    public static let supportsHardwareHEVC444Encode: Bool =
        supportsHardwareHEVCEncode && probeHEVCProfile("HEVC_Main444_AutoLevel", bitDepth: nil)

    /// `true` when a hardware AV1 encoder is available on this machine.
    public static let supportsHardwareAV1Encode: Bool = detectHardwareEncoder(codecType: av1CodecType)

    private static func detectHardwareEncoder(codecType: CMVideoCodecType) -> Bool {
        #if os(macOS)
        var listCF: CFArray?
        guard VTCopyVideoEncoderList(nil, &listCF) == noErr,
              let encoders = listCF as? [[String: Any]] else {
            return false
        }
        let codecKey = kVTVideoEncoderList_CodecType as String
        let hardwareKey = kVTVideoEncoderList_IsHardwareAccelerated as String
        for encoder in encoders {
            guard let codecNumber = encoder[codecKey] as? NSNumber,
                  codecNumber.uint32Value == codecType else { continue }
            if (encoder[hardwareKey] as? Bool) == true {
                return true
            }
        }
        return false
        #else
        return false
        #endif
    }

    private static func probeHEVCProfile(_ profileLevel: String, bitDepth: Int?) -> Bool {
        #if os(macOS)
        var encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        #if arch(arm64)
        encoderSpec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        #endif
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 128,
            height: 128,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else { return false }
        defer { VTCompressionSessionInvalidate(session) }

        let profileStatus = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ProfileLevel,
            value: profileLevel as CFString
        )
        guard profileStatus == noErr else { return false }

        if let bitDepth {
            let depthStatus = VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_OutputBitDepth,
                value: NSNumber(value: bitDepth)
            )
            if depthStatus != noErr {
                return false
            }
        }
        return true
        #else
        return false
        #endif
    }
}
