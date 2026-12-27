#if os(iOS)
import AVFoundation
import Foundation
import Speech

/// On-device dictation so the user can "type" into the remote Mac by voice — the transcript is
/// injected as text input on the host. Uses `requiresOnDeviceRecognition` so audio never leaves
/// the phone.
/// ponytail: SFSpeechRecognizer on-device is the stable path; iOS 26 SpeechAnalyzer/SpeechTranscriber
/// is the modern upgrade once its asset-install + streaming surface earns its keep.
@MainActor
final class VoiceDictationService: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var transcript = ""
    @Published private(set) var errorMessage: String?

    /// Emitted with the final transcript when recording stops, for injection into the host.
    var onText: ((String) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale.current)
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var isStarting = false
    private var cancelledDuringStart = false
    private var activeSessionToken = UUID()
    private var audioObservers: [NSObjectProtocol] = []

    deinit {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func toggle() {
        if isRecording {
            stop()
        } else if !isStarting {
            Task { await start() }
        }
    }

    func start() async {
        guard !isRecording && !isStarting else { return }
        isStarting = true
        cancelledDuringStart = false
        defer { isStarting = false }

        guard await Self.authorize() else {
            if !cancelledDuringStart {
                errorMessage = String(localized: "Allow Microphone and Speech Recognition in Settings to dictate.")
            }
            return
        }
        guard !cancelledDuringStart, !Task.isCancelled else {
            cancelledDuringStart = false
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = String(localized: "Speech recognition isn’t available right now.")
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            errorMessage = String(localized: "On-device dictation isn’t downloaded for this language yet.")
            return
        }
        do {
            _ = SessionAudioPolicy.shared.acquire(.dictation)
            installAudioObservers()

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            self.request = request

            let input = audioEngine.inputNode
            input.removeTap(onBus: 0)
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                errorMessage = String(localized: "Microphone input isn’t available right now.")
                teardown()
                return
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            audioEngine.prepare()
            try audioEngine.start()

            guard !cancelledDuringStart, !Task.isCancelled else {
                teardown()
                return
            }

            let token = UUID()
            activeSessionToken = token
            transcript = ""
            errorMessage = nil
            isRecording = true
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.isRecording, self.activeSessionToken == token else { return }
                    if let result { self.transcript = result.bestTranscription.formattedString }
                    if result?.isFinal == true {
                        let finalText = self.transcript
                        self.teardown()
                        if !finalText.isEmpty { self.onText?(finalText) }
                    } else if let error {
                        let nsErr = error as NSError
                        // Ignore expected cancellation codes (e.g. user tapped Stop/Cancel).
                        if nsErr.code != 216 && nsErr.code != 203 {
                            self.errorMessage = error.localizedDescription
                        }
                        self.teardown()
                    }
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            teardown()
        }
    }

    /// Stop and emit whatever has been recognized so far (don't wait for a final result —
    /// the user tapped stop because they're done speaking).
    func stop() {
        if isStarting {
            cancelledDuringStart = true
        }
        guard isRecording else { return }
        let final = transcript
        teardown()
        if !final.isEmpty { onText?(final) }
    }

    /// Cancel recording and discard the partial transcript without typing it into the Mac.
    /// Also cancels an in-flight start waiting on the Microphone/Speech permission dialog.
    func cancel() {
        if isStarting {
            cancelledDuringStart = true
        }
        guard isRecording || isStarting else { return }
        teardown()
    }

    private func installAudioObservers() {
        removeAudioObservers()
        let center = NotificationCenter.default
        audioObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isRecording,
                      let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw),
                      type == .began else { return }
                self.stop()
            }
        })
        audioObservers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
                self.stop()
            }
        })
    }

    private func removeAudioObservers() {
        for observer in audioObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        audioObservers.removeAll()
    }

    private func teardown() {
        activeSessionToken = UUID()
        removeAudioObservers()
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning { audioEngine.stop() }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        transcript = ""
        isRecording = false
        SessionAudioPolicy.shared.release(.dictation)
    }

    private static func authorize() async -> Bool {
        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard micGranted else { return false }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0 == .authorized) }
        }
    }
}
#endif
