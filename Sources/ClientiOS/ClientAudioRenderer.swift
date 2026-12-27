@preconcurrency import AVFoundation
import AudioToolbox
import Foundation
import SharedProtocol
import SharedUtilities

/// Serializes Opus and AAC decoding off the main actor so audio frames never stall UI rendering.
private final class AudioDecodeWorker: @unchecked Sendable {
    private static let maxPendingDecodes = 8
    private let queue = DispatchQueue(label: "com.mesutcy.remotedesktop.audio-decode", qos: .userInitiated)
    private let pendingLock = NSLock()
    private var pendingCount = 0
    private var aacDecoder: AVAudioConverter?
    private var aacDecoderKey: String = ""
    private var opusDecoder: OpusAudioDecoder?
    private var opusDecoderKey: String = ""

    func reset() {
        queue.async {
            self.aacDecoder = nil
            self.aacDecoderKey = ""
            self.opusDecoder = nil
            self.opusDecoderKey = ""
        }
    }

    @discardableResult
    func decode(
        _ message: AudioFrameMessage,
        format: AVAudioFormat,
        completion: @escaping @Sendable (AVAudioPCMBuffer?) -> Void
    ) -> Bool {
        let accepted: Bool = pendingLock.withLock {
            guard pendingCount < Self.maxPendingDecodes else { return false }
            pendingCount += 1
            return true
        }
        guard accepted else { return false }

        queue.async {
            defer {
                self.pendingLock.withLock {
                    self.pendingCount = max(0, self.pendingCount - 1)
                }
            }
            let buffer: AVAudioPCMBuffer?
            if message.codec == "opus" {
                buffer = self.decodeOpus(message, format: format)
            } else {
                buffer = self.decodeAAC(message, format: format)
            }
            // Dispatch onto main queue directly from this serial worker so frames arrive
            // on the main actor in strict FIFO order (unlike per-frame unstructured Tasks).
            DispatchQueue.main.async {
                completion(buffer)
            }
        }
        return true
    }

    private func decodeOpus(_ message: AudioFrameMessage, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let key = "\(message.sampleRate)_\(message.channelCount)"
        if opusDecoderKey != key {
            opusDecoderKey = key
            opusDecoder = OpusAudioDecoder(sampleRate: Int(message.sampleRate), channelCount: message.channelCount)
        }
        guard let dec = opusDecoder, let interleaved = dec.decode(message.audioData), !interleaved.isEmpty else { return nil }
        let channels = message.channelCount
        let frames = interleaved.count / channels
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let chans = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        for f in 0..<frames {
            for c in 0..<channels {
                chans[c][f] = interleaved[f * channels + c]
            }
        }
        return buffer
    }

    private func decodeAAC(_ message: AudioFrameMessage, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let key = "\(message.sampleRate)_\(message.channelCount)"
        if aacDecoderKey != key {
            aacDecoderKey = key
            aacDecoder = makeAACDecoder(sampleRate: message.sampleRate, channelCount: message.channelCount, pcmFormat: format)
        }
        guard let converter = aacDecoder else { return nil }
        let data = message.audioData
        let compressedBuffer = AVAudioCompressedBuffer(
            format: converter.inputFormat,
            packetCapacity: 1,
            maximumPacketSize: data.count
        )
        data.copyBytes(to: compressedBuffer.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        compressedBuffer.byteLength = UInt32(data.count)
        compressedBuffer.packetCount = 1
        compressedBuffer.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(data.count)
        )
        guard let pcmBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: 1024
        ) else { return nil }

        var inputConsumed = false
        var error: NSError?
        let status = converter.convert(to: pcmBuffer, error: &error) { _, inputStatus in
            if inputConsumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            inputStatus.pointee = .haveData
            return compressedBuffer
        }
        guard status != .error, pcmBuffer.frameLength > 0 else { return nil }
        return pcmBuffer
    }

    private func makeAACDecoder(sampleRate: Double, channelCount: Int, pcmFormat: AVAudioFormat) -> AVAudioConverter? {
        var aacASBD = AudioStreamBasicDescription()
        aacASBD.mSampleRate = sampleRate
        aacASBD.mFormatID = kAudioFormatMPEG4AAC
        aacASBD.mFormatFlags = 2 // kMPEG4Object_AAC_LC
        aacASBD.mChannelsPerFrame = UInt32(channelCount)
        aacASBD.mFramesPerPacket = 1024
        guard let aacFormat = AVAudioFormat(streamDescription: &aacASBD) else { return nil }
        return AVAudioConverter(from: aacFormat, to: pcmFormat)
    }
}

/// Coordinates iOS `AVAudioSession` configuration across remote audio playback,
/// Picture in Picture, and voice dictation so no consumer tears down or downgrades
/// another consumer's session.
@MainActor
final class SessionAudioPolicy {
    enum Consumer: Hashable, Sendable {
        case remoteAudio
        case pictureInPicture
        case dictation
    }

    struct Configuration: Equatable, Sendable {
        enum Category: Equatable, Sendable {
            case playback
            case playAndRecord
        }
        enum Mode: Equatable, Sendable {
            case `default`
            case moviePlayback
            case measurement
        }

        let category: Category
        let mode: Mode
        let mixWithOthers: Bool
        let defaultToSpeaker: Bool
    }

    static let shared = SessionAudioPolicy()

    private(set) var activeConsumers: Set<Consumer> = []

    /// Pure policy decision so unit tests can verify priority and mixability on macOS.
    static func configuration(for consumers: Set<Consumer>) -> Configuration? {
        if consumers.contains(.dictation) {
            return Configuration(
                category: .playAndRecord,
                mode: .measurement,
                mixWithOthers: true,
                defaultToSpeaker: true
            )
        }
        if consumers.contains(.pictureInPicture) {
            // Non-mixable `.playback` + `.moviePlayback` satisfies iOS PiP and
            // automatic-from-inline eligibility even when remote audio is silent or muted.
            return Configuration(
                category: .playback,
                mode: .moviePlayback,
                mixWithOthers: false,
                defaultToSpeaker: false
            )
        }
        if consumers.contains(.remoteAudio) {
            return Configuration(
                category: .playback,
                mode: .default,
                mixWithOthers: true,
                defaultToSpeaker: false
            )
        }
        return nil
    }

    @discardableResult
    func acquire(_ consumer: Consumer) -> Bool {
        activeConsumers.insert(consumer)
        return applyCurrentConfiguration()
    }

    func release(_ consumer: Consumer) {
        activeConsumers.remove(consumer)
        _ = applyCurrentConfiguration()
    }

    @discardableResult
    func applyCurrentConfiguration() -> Bool {
        #if os(iOS) || os(tvOS) || os(watchOS)
        let session = AVAudioSession.sharedInstance()
        guard let config = Self.configuration(for: activeConsumers) else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return true
        }
        let category: AVAudioSession.Category = config.category == .playAndRecord ? .playAndRecord : .playback
        let mode: AVAudioSession.Mode = switch config.mode {
        case .default: .default
        case .moviePlayback: .moviePlayback
        case .measurement: .measurement
        }
        var options: AVAudioSession.CategoryOptions = []
        if config.mixWithOthers { options.insert(.mixWithOthers) }
        if config.defaultToSpeaker { options.insert(.defaultToSpeaker) }
        do {
            try session.setCategory(category, mode: mode, options: options)
            try session.setActive(true)
            return true
        } catch {
            return false
        }
        #else
        return true
        #endif
    }
}

/// Receives AudioFrameMessage packets from the Mac host, decodes Opus or AAC-LC to Float32 PCM
/// off the main actor, and plays them via AVAudioEngine + AVAudioPlayerNode.
@MainActor
final class ClientAudioRenderer: ObservableObject {

    private static let maxQueuedBuffers = 6
    private static let maxEngineRetries = 8
    /// Hard upper bound on a single compressed audio packet (64 KiB) to prevent memory spikes.
    private static let maxAudioPacketBytes = 65_536

    @Published private(set) var isActive = false
    @Published var isMuted = false

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var lastFrameID: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var queuedBufferCount: Int = 0
    private var engineRetryCount: Int = 0

    private let decodeWorker = AudioDecodeWorker()

    private var configurationObserver: NSObjectProtocol?
    #if os(iOS) || os(tvOS) || os(watchOS)
    private var interruptionObserver: NSObjectProtocol?
    #endif
    private var pendingFormat: AVAudioFormat?

    // MARK: - Lifecycle

    func start() {
        guard !isActive else { return }
        isActive = true
        sessionGeneration &+= 1
        engineRetryCount = 0
        lastFrameID = 0
        observeAudioInterruptions()
        // Defer engine start off the SwiftUI appearance/layout pass. Starting
        // AVAudioPlayerNode during window ordering (especially right after sleep/wake)
        // can raise an ObjC exception that AppKit turns into a hard crash.
        DispatchQueue.main.async { [weak self] in
            self?.setupEngineIfNeeded()
        }
    }

    func stop() {
        guard isActive else { return }
        sessionGeneration &+= 1
        removeInterruptionObserver()
        tearDownEngine()
        pendingFormat = nil
        decodeWorker.reset()
        lastFrameID = 0
        engineRetryCount = 0
        isActive = false
        SessionAudioPolicy.shared.release(.remoteAudio)
    }

    // MARK: - Receive

    func receive(_ message: AudioFrameMessage) {
        guard isActive, !isMuted, message.codec == "aac" || message.codec == "opus" else { return }

        // Detect a host reconnect that restarted frame IDs from 0.
        if message.frameID < 4 && lastFrameID > 16 {
            lastFrameID = 0
        }
        // `frameID + 4` traps on a near-max ID from a malformed frame.
        if lastFrameID > message.frameID, lastFrameID - message.frameID > 4 { return }
        lastFrameID = max(lastFrameID, message.frameID)

        // sampleRate/channelCount come from the remote peer — invalid values make AVAudioFormat
        // return nil; a force-unwrap here would let a malformed audio frame crash the client.
        // Bound to sane audio ranges so a malformed/hostile frame can't request an absurd format.
        guard message.sampleRate >= 8000, message.sampleRate <= 192_000,
              message.channelCount >= 1, message.channelCount <= 8,
              let neededFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: message.sampleRate,
                channels: AVAudioChannelCount(message.channelCount),
                interleaved: false
              ) else { return }

        if playbackFormat != neededFormat || playerNode == nil || engine?.isRunning != true {
            playbackFormat = neededFormat
            engineRetryCount = 0
            rebuildEngine(format: neededFormat)
        }

        guard playerNode != nil,
              !message.audioData.isEmpty,
              message.audioData.count <= Self.maxAudioPacketBytes else { return }
        // Bound queued buffers so jitter bursts never accumulate multi-second audio lag.
        guard queuedBufferCount < Self.maxQueuedBuffers else { return }

        let generation = sessionGeneration
        _ = decodeWorker.decode(message, format: neededFormat) { [weak self] buffer in
            guard let buffer else { return }
            MainActor.assumeIsolated {
                guard let self,
                      self.isActive,
                      !self.isMuted,
                      self.sessionGeneration == generation,
                      self.playbackFormat == neededFormat,
                      let player = self.playerNode,
                      self.engine?.isRunning == true,
                      self.queuedBufferCount < Self.maxQueuedBuffers else { return }
                self.queuedBufferCount += 1
                // Schedule synchronously in strict FIFO order on the main thread; the playback
                // completion callback decrements the queue depth on the main actor.
                player.scheduleBuffer(buffer) { [weak self] in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.sessionGeneration == generation else { return }
                            self.queuedBufferCount = max(0, self.queuedBufferCount - 1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Engine Setup

    private func setupEngineIfNeeded() {
        guard isActive, engine == nil else { return }
        setupEngine()
    }

    private func setupEngine() {
        guard let defaultFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48000,
            channels: 2,
            interleaved: false
        ) else { return }
        rebuildEngine(format: defaultFormat)
    }

    private func tearDownEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        playbackFormat = nil
        queuedBufferCount = 0
    }

    private func rebuildEngine(format: AVAudioFormat?) {
        // Bump generation before tearing down so any in-flight decoded buffers or
        // playback completion callbacks from the previous engine are ignored.
        sessionGeneration &+= 1
        tearDownEngine()

        guard let format else { return }
        pendingFormat = format

        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: format)
        newEngine.mainMixerNode.outputVolume = 1.0

        // After sleep/wake CoreAudio can briefly expose a zero sample-rate device.
        // Starting the player in that state raises NSException on recent macOS builds.
        let outputFormat = newEngine.outputNode.outputFormat(forBus: 0)
        guard outputFormat.sampleRate > 0, outputFormat.channelCount > 0 else {
            scheduleEngineRetry()
            return
        }

        do {
            #if os(iOS) || os(tvOS) || os(watchOS)
            _ = SessionAudioPolicy.shared.acquire(.remoteAudio)
            #endif
            newEngine.prepare()
            try newEngine.start()
            guard newEngine.isRunning else {
                scheduleEngineRetry()
                return
            }
            try ObjCExceptionCatcher.startAudioPlayerNode(newPlayer)
            engine = newEngine
            playerNode = newPlayer
            playbackFormat = format
            pendingFormat = nil
            engineRetryCount = 0
            observeEngineConfigurationChanges(newEngine)
        } catch {
            engine = nil
            playerNode = nil
            scheduleEngineRetry()
        }
    }

    private func observeEngineConfigurationChanges(_ engine: AVAudioEngine) {
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                self.engineRetryCount = 0
                let format = self.pendingFormat ?? self.playbackFormat
                self.rebuildEngine(format: format)
            }
        }
    }

    private func observeAudioInterruptions() {
        #if os(iOS) || os(tvOS) || os(watchOS)
        removeInterruptionObserver()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isActive,
                      let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.tearDownEngine()
                case .ended:
                    self.engineRetryCount = 0
                    let format = self.pendingFormat ?? self.playbackFormat
                    self.rebuildEngine(format: format ?? AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: 48000,
                        channels: 2,
                        interleaved: false
                    ))
                @unknown default:
                    break
                }
            }
        }
        #endif
    }

    private func removeInterruptionObserver() {
        #if os(iOS) || os(tvOS) || os(watchOS)
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        #endif
    }

    private func scheduleEngineRetry() {
        guard isActive, engineRetryCount < Self.maxEngineRetries else { return }
        engineRetryCount += 1
        let delay = min(0.35 * Double(engineRetryCount), 2.5)
        let format = pendingFormat ?? playbackFormat
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isActive, self.engine == nil else { return }
            self.rebuildEngine(format: format)
        }
    }
}
