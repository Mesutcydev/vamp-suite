#if os(iOS)
import CoreImage
import CoreVideo
import Diagnostics
import SwiftUI
#if canImport(Translation)
import Translation
#endif
import UIKit

/// Snapshot source for Screen AI: either the Sync renderer's decoded pixel buffer or
/// the Screen Sharing (RFB) session's cached `CGImage` frame.
enum ScreenAIFrameSource {
    case pixelBuffer(CVPixelBuffer)
    case image(CGImage)
}

/// "Screen AI" tools over the live remote stream — all on-device:
///  1. Read screen text (Vision OCR) so you can copy text that's otherwise trapped in the video.
///  2. Ask about this screen (OCR → on-device Foundation Model).
///  3. Translate the screen text (Apple's Translation framework).
///  4. Dictate to the remote Mac (on-device speech → injected as text input on the host).
///  5. Automate — plan a few input steps and run them on the host after review.
///
/// The frame is snapshotted when the sheet opens (and on demand) so every tool has a stable
/// image to work on, and on-device-AI availability is shown up front so the LLM tools never
/// just silently do nothing.
struct ScreenAIToolsView: View {
    /// Supplies the current screen snapshot (pixel buffer for Sync, CGImage for RFB).
    let frameSource: () -> ScreenAIFrameSource?
    /// Sends recognized speech / typed text to the host as keyboard text.
    let onSendText: (String) -> Void
    /// Sends a single key press (full down+up) to the host, e.g. Return (36).
    let onSendKey: (UInt16) -> Void
    /// When false (View Only), local read/ask/translate remain available while dictation and
    /// automation actions that send input to the Mac are disabled.
    var allowsRemoteInput: Bool = true

    /// Convenience initializer for pixel-buffer sources (Vamp Sync renderer).
    init(
        frameProvider: @escaping () -> CVPixelBuffer?,
        onSendText: @escaping (String) -> Void,
        onSendKey: @escaping (UInt16) -> Void,
        allowsRemoteInput: Bool = true
    ) {
        self.init(
            frameSource: { frameProvider().map { ScreenAIFrameSource.pixelBuffer($0) } },
            onSendText: onSendText,
            onSendKey: onSendKey,
            allowsRemoteInput: allowsRemoteInput
        )
    }

    /// General initializer accepting a pixel buffer or CGImage snapshot source.
    init(
        frameSource: @escaping () -> ScreenAIFrameSource?,
        onSendText: @escaping (String) -> Void,
        onSendKey: @escaping (UInt16) -> Void,
        allowsRemoteInput: Bool = true
    ) {
        self.frameSource = frameSource
        self.onSendText = onSendText
        self.onSendKey = onSendKey
        self.allowsRemoteInput = allowsRemoteInput
    }

    @StateObject private var voice = VoiceDictationService()
    @Environment(\.dismiss) private var dismiss

    /// The screen image the tools analyze — captured when the sheet opens, refreshable.
    @State private var snapshot: UIImage?
    @State private var isCapturing = false

    @State private var ocrText = ""
    @State private var isRecognizing = false
    @State private var question = ""
    @State private var answer = ""
    @State private var isAsking = false

    @State private var translatedText = ""
    @State private var isTranslating = false
    @State private var pendingTranslationText = ""
    @State private var translationTriggerID = UUID()

    @State private var instruction = ""
    @State private var plan: [RemoteActionPlanner.Step] = []
    @State private var isPlanning = false
    @State private var planError = ""

    private static let ciContext = CIContext()

    /// Maps normalized key names from `RemoteActionPlanner` to macOS virtual key codes.
    /// Returns `nil` for unknown keys instead of silently falling back to Escape.
    static func virtualKeyCode(for keyName: String) -> UInt16? {
        switch keyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "return", "enter": return 36
        case "tab": return 48
        case "space", "spacebar": return 49
        case "delete", "backspace": return 51
        case "forwarddelete", "forward_delete", "del": return 117
        case "escape", "esc": return 53
        case "left", "arrowleft", "arrow_left": return 123
        case "right", "arrowright", "arrow_right": return 124
        case "down", "arrowdown", "arrow_down": return 125
        case "up", "arrowup", "arrow_up": return 126
        case "home": return 115
        case "end": return 119
        case "pageup", "page_up", "pgup": return 116
        case "pagedown", "page_down", "pgdn": return 121
        case "f1": return 122
        case "f2": return 120
        case "f3": return 99
        case "f4": return 118
        case "f5": return 96
        case "f6": return 97
        case "f7": return 98
        case "f8": return 100
        case "f9": return 101
        case "f10": return 109
        case "f11": return 103
        case "f12": return 111
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "=": return 24
        case "9": return 25
        case "7": return 26
        case "-": return 27
        case "8": return 28
        case "0": return 29
        case "]": return 30
        case "o": return 31
        case "u": return 32
        case "[": return 33
        case "i": return 34
        case "p": return 35
        case "l": return 37
        case "j": return 38
        case "'": return 39
        case "k": return 40
        case ";": return 41
        case "\\": return 42
        case ",": return 43
        case "/": return 44
        case "n": return 45
        case "m": return 46
        case ".": return 47
        default: return nil
        }
    }

    /// Reason the on-device model can't run (device/Settings), or nil when it's ready. Ask &
    /// Automate need it; OCR, Translate and Dictate don't.
    private var aiUnavailableReason: String? {
        if case .unavailable(let why) = LogExplainer.availability { return why }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                captureSection
                if let reason = aiUnavailableReason {
                    Section {
                        Label(reason, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } header: { Text("On-device AI") }
                }
                readSection
                askSection
                if #available(iOS 18.0, *) {
                    translateSection
                }
                dictateSection
                automateSection
            }
            .navigationTitle("Screen AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .onAppear { voice.onText = onSendText; captureScreen() }
            .onDisappear { if voice.isRecording { voice.stop() } }
            .modifier(ScreenAITranslationModifier(
                triggerID: translationTriggerID,
                pendingText: pendingTranslationText,
                onResult: { text in
                    translatedText = text
                    isTranslating = false
                }
            ))
        }
    }

    // MARK: - Sections

    private var captureSection: some View {
        Section {
            if let snapshot {
                Image(uiImage: snapshot)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 130)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Button { captureScreen() } label: {
                    row("Recapture screen", system: "arrow.clockwise", busy: isCapturing, busyLabel: "Capturing…")
                }
                .disabled(isCapturing)
            } else {
                Label("Waiting for the screen — keep this open and tap Recapture.", systemImage: "hourglass")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button { captureScreen() } label: {
                    row("Recapture screen", system: "arrow.clockwise", busy: isCapturing, busyLabel: "Capturing…")
                }
                .disabled(isCapturing)
            }
        } header: {
            Text("Screen snapshot")
        } footer: {
            Text("Everything below runs on-device on this snapshot of the remote screen.")
        }
    }

    private var readSection: some View {
        Section("Read text on the screen") {
            Button { recognize() } label: {
                row("Read screen text", system: "text.viewfinder", busy: isRecognizing, busyLabel: "Reading…")
            }
            .disabled(isRecognizing || snapshot == nil)
            if !ocrText.isEmpty {
                Text(ocrText)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                Button { UIPasteboard.general.string = ocrText } label: {
                    Label("Copy all", systemImage: "doc.on.doc")
                }
            }
        }
    }

    private var askSection: some View {
        Section("Ask about this screen") {
            TextField("e.g. What does this error mean?", text: $question, axis: .vertical)
            Button { ask() } label: {
                row("Ask", system: "sparkles", busy: isAsking, busyLabel: "Thinking…")
            }
            .disabled(isAsking || snapshot == nil || aiUnavailableReason != nil
                      || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !answer.isEmpty {
                Text(answer).textSelection(.enabled)
                Text("On-device · Apple Intelligence")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var translateSection: some View {
        Section("Translate this screen") {
            Button { translate() } label: {
                row("Translate screen text", system: "character.book.closed", busy: isTranslating, busyLabel: "Translating…")
            }
            .disabled(isTranslating || snapshot == nil)
            if !translatedText.isEmpty {
                Text(translatedText).textSelection(.enabled)
            }
        }
    }

    private var dictateSection: some View {
        Section("Dictate to the remote Mac") {
            if !allowsRemoteInput {
                Label("Turn off View Only to dictate to the remote Mac.", systemImage: "eye")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Button { voice.toggle() } label: {
                    Label(voice.isRecording ? "Stop & send" : "Start dictation",
                          systemImage: voice.isRecording ? "stop.circle.fill" : "mic.fill")
                        .foregroundStyle(voice.isRecording ? Color.red : Color.accentColor)
                }
                if voice.isRecording || !voice.transcript.isEmpty {
                    Text(voice.transcript.isEmpty ? "Listening…" : voice.transcript)
                        .foregroundStyle(.secondary)
                }
                if let err = voice.errorMessage {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    private var automateSection: some View {
        Section("Automate — review before it runs") {
            if !allowsRemoteInput {
                Label("Turn off View Only to run automated steps on the Mac.", systemImage: "eye")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                TextField("e.g. type my email then press enter", text: $instruction, axis: .vertical)
                Button { makePlan() } label: {
                    row("Plan steps", system: "wand.and.stars", busy: isPlanning, busyLabel: "Planning…")
                }
                .disabled(isPlanning || aiUnavailableReason != nil
                          || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ForEach(plan) { step in
                    Label(step.display, systemImage: step.kind == .type ? "text.cursor" : "return")
                        .font(.footnote)
                }
                if !plan.isEmpty {
                    Button(role: .destructive) { runPlan() } label: {
                        Label("Run on Mac", systemImage: "play.fill")
                    }
                }
                if !planError.isEmpty {
                    Text(planError).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    /// A button label with an inline spinner while the action runs.
    private func row(_ title: String, system: String, busy: Bool, busyLabel: String) -> some View {
        HStack {
            Label(busy ? busyLabel : title, systemImage: system)
            if busy { Spacer(); ProgressView() }
        }
    }

    // MARK: - Frame capture

    /// Grab the current decoded frame into `snapshot` off the main thread.
    private func captureScreen() {
        guard let source = frameSource() else { return }
        switch source {
        case .image(let cgImage):
            snapshot = UIImage(cgImage: cgImage)
            isCapturing = false
        case .pixelBuffer(let pixelBuffer):
            isCapturing = true
            let context = Self.ciContext
            Task.detached(priority: .userInitiated) {
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                let cg = context.createCGImage(ciImage, from: ciImage.extent)
                let image = cg.map { UIImage(cgImage: $0) }
                await MainActor.run {
                    snapshot = image
                    isCapturing = false
                }
            }
        }
    }

    // MARK: - Actions

    private func recognize() {
        guard let image = snapshot?.cgImage else { return }
        isRecognizing = true
        ocrText = ""
        Task {
            let text = await ScreenTextRecognizer.recognizeText(in: image)
            await MainActor.run {
                ocrText = text.isEmpty ? "No text found on this screen." : text
                isRecognizing = false
            }
        }
    }

    private func ask() {
        guard let image = snapshot?.cgImage else { return }
        let q = question
        isAsking = true
        answer = ""
        Task {
            let result = await ScreenExplainer.answer(question: q, about: image)
            await MainActor.run {
                answer = result?.text ?? "Couldn’t answer that — the on-device model didn’t respond. Try again."
                isAsking = false
            }
        }
    }

    private func translate() {
        guard let image = snapshot?.cgImage else { return }
        isTranslating = true
        translatedText = ""
        Task {
            let text = await ScreenTextRecognizer.recognizeText(in: image)
            await MainActor.run {
                guard !text.isEmpty else {
                    translatedText = "No text found on this screen."
                    isTranslating = false
                    return
                }
                pendingTranslationText = String(text.prefix(2000))
                // A fresh trigger ID starts the translation task on iOS 18+.
                translationTriggerID = UUID()
            }
        }
    }

    private func makePlan() {
        let text = instruction
        isPlanning = true
        plan = []
        planError = ""
        Task {
            let steps = await RemoteActionPlanner.plan(instruction: text)
            await MainActor.run {
                isPlanning = false
                if steps.isEmpty {
                    planError = "Couldn’t build a plan from that. Try rephrasing it as simple steps."
                } else {
                    plan = steps
                }
            }
        }
    }

    private func runPlan() {
        guard allowsRemoteInput else {
            planError = "Turn off View Only to run automated steps."
            return
        }
        let steps = plan
        plan = []
        instruction = ""
        planError = ""
        Task {
            for step in steps {
                switch step.kind {
                case .type:
                    onSendText(step.value)
                case .key:
                    guard let code = Self.virtualKeyCode(for: step.value) else {
                        await MainActor.run {
                            planError = "Stopped: unrecognized key “\(step.value)”."
                        }
                        return
                    }
                    onSendKey(code)
                }
                // Small gap so the host's input pipeline preserves step order under load.
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
}

private struct ScreenAITranslationModifier: ViewModifier {
    let triggerID: UUID
    let pendingText: String
    let onResult: @MainActor (String) -> Void

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.modifier(ScreenAITranslationTask18(
                triggerID: triggerID,
                pendingText: pendingText,
                onResult: onResult
            ))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct ScreenAITranslationTask18: ViewModifier {
    let triggerID: UUID
    let pendingText: String
    let onResult: @MainActor (String) -> Void
    @State private var config: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .onChange(of: triggerID) { _, _ in
                guard !pendingText.isEmpty else { return }
                if var existing = config {
                    existing.invalidate()
                    config = existing
                } else {
                    config = TranslationSession.Configuration(source: nil, target: Locale.current.language)
                }
            }
            .translationTask(config) { session in
                do {
                    let response = try await session.translate(pendingText)
                    await MainActor.run { onResult(response.targetText) }
                } catch {
                    await MainActor.run { onResult(String(localized: "Couldn’t translate this screen.")) }
                }
            }
    }
}
#endif
#endif
