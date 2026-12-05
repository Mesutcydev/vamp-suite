import XCTest
@preconcurrency import CoreMedia
@testable import HostApp
import TransportWebRTC

final class HostAudioSilenceTests: XCTestCase {

    /// Silence is sent only for the hangover after the last sound, then nothing until sound returns.
    func testStopsSendingSilenceAfterHangoverAndResumesOnSound() async throws {
        let sent = SentCounter()
        let pipeline = HostAudioCapturePipeline()
        await pipeline.activate(sessionID: UUID(), preferOpus: true) { _ in sent.increment() }

        func feed(_ count: Int, tone: Bool) async throws {
            for _ in 0..<count { await pipeline.didCaptureAudioBuffer(try Self.buffer(tone: tone)) }
        }

        try await feed(10, tone: true)         // 10 × 20 ms of sound: one Opus packet each
        XCTAssertEqual(sent.value, 10)

        try await feed(100, tone: false)       // 2 s of silence: only ~1 s of it goes out
        let afterSilence = sent.value
        XCTAssertGreaterThanOrEqual(afterSilence - 10, 45)
        XCTAssertLessThanOrEqual(afterSilence - 10, 51)

        try await feed(20, tone: false)        // still silent: nothing more is sent
        XCTAssertEqual(sent.value, afterSilence)

        try await feed(5, tone: true)          // sound resumes immediately
        XCTAssertEqual(sent.value, afterSilence + 5)
    }

    /// 20 ms of 48 kHz stereo Float32 in ScreenCaptureKit's planar layout.
    private static func buffer(tone: Bool) throws -> CMSampleBuffer {
        let frames = 960, channels = 2
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        try check(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                                 magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                 formatDescriptionOut: &format))
        let samples = (0..<frames * channels).map { tone ? 0.25 * sin(Float($0 % frames) * 0.1) : 0 }
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                                     blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                     dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                     blockBufferOut: &block))
        try samples.withUnsafeBytes {
            try check(CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!,
                                                    offsetIntoDestination: 0, dataLength: bytes))
        }
        var sampleBuffer: CMSampleBuffer?
        try check(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: frames,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sampleBuffer))
        return sampleBuffer!
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

private final class SentCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
