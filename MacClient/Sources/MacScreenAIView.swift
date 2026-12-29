import AppKit
import CoreImage
import CoreVideo
import Diagnostics
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Full macOS virtual key-code lookup for Screen AI automation steps.
/// Intentionally returns `nil` for unknown key names so automation never
/// falls back to pressing Escape by mistake.
enum MacScreenAIKeyMapping {
    static func keyCode(for name: String) -> UInt16? {
        let normalized = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")

        switch normalized {
        case "return", "enter", "kp_enter": return 36
        case "tab": return 48
        case "space", "spacebar": return 49
        case "backspace", "delete", "del": return 51
        case "escape", "esc": return 53
        case "forward_delete", "fwd_delete": return 117
        case "left", "left_arrow", "arrow_left": return 123
        case "right", "right_arrow", "arrow_right": return 124
        case "down", "down_arrow", "arrow_down": return 125
        case "up", "up_arrow", "arrow_up": return 126
        case "home": return 115
        case "end": return 119
        case "page_up", "pageup", "pgup": return 116
        case "page_down", "pagedown", "pgdn": return 121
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
        case "equal", "=": return 24
        case "9": return 25
        case "7": return 26
        case "minus", "-": return 27
        case "8": return 28
        case "0": return 29
        case "o": return 31
        case "u": return 32
        case "i": return 34
        case "p": return 35
        case "l": return 37
        case "j": return 38
        case "k": return 40
        case "n": return 45
        case "m": return 46
        default: return nil
        }
    }
}

/// Snapshot source for Screen AI: either the Sync renderer's decoded pixel buffer or
/// the Screen Sharing (RFB) session's cached `CGImage` frame.
enum ScreenAIFrameSource {
    case pixelBuffer(CVPixelBuffer)
    case image(CGImage)
}

/// "Screen AI" for the Mac client — on-device OCR (read/copy/translate text off the live
/// remote screen), ask-about-screen, and a confirm-first automation agent. Reuses the shared
/// `Diagnostics` Foundation-Models / Vision services.
struct MacScreenAIView: View {
    let frameSource: () -> ScreenAIFrameSource?
    let canRunPlan: () -> Bool
    let readinessMessage: () -> String?
    let onSendText: (String) -> Void
    let onSendKey: (UInt16) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var snapshot: NSImage?
    @State private var snapshotCG: CGImage?
    @State private var ocrText = ""
    @State private var isRecognizing = false
    @State private var question = ""
    @State private var answer = ""
    @State private var isAsking = false
    @State private var instruction = ""
    @State private var plan: [RemoteActionPlanner.Step] = []
    @State private var isPlanning = false
    @State private var isRunningPlan = false
    @State private var planError = ""
    @State private var showsTranslation = false
    @State private var textToTranslate = ""
    @State private var activeTask: Task<Void, Never>?
    @State private var taskGeneration: UInt64 = 0

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(
        frameSource: @escaping () -> ScreenAIFrameSource?,
        canRunPlan: @escaping () -> Bool = { true },
        readinessMessage: @escaping () -> String? = { nil },
        onSendText: @escaping (String) -> Void,
        onSendKey: @escaping (UInt16) -> Void
    ) {
        self.frameSource = frameSource
        self.canRunPlan = canRunPlan
        self.readinessMessage = readinessMessage
        self.onSendText = onSendText
        self.onSendKey = onSendKey
    }

    /// Convenience initializer for pixel-buffer sources (Vamp Sync renderer).
    init(
        frameProvider: @escaping () -> CVPixelBuffer?,
        canRunPlan: @escaping () -> Bool = { true },
        readinessMessage: @escaping () -> String? = { nil },
        onSendText: @escaping (String) -> Void,
        onSendKey: @escaping (UInt16) -> Void
    ) {
        self.init(
            frameSource: { frameProvider().map { ScreenAIFrameSource.pixelBuffer($0) } },
            canRunPlan: canRunPlan,
            readinessMessage: readinessMessage,
            onSendText: onSendText,
            onSendKey: onSendKey
        )
    }

    private var aiUnavailableReason: String? {
        if case .unavailable(let why) = LogExplainer.availability { return why }
        return nil
    }

    private var isBusy: Bool {
        isRecognizing || isAsking || isPlanning || isRunningPlan
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Screen AI", systemImage: "sparkles").font(.headline)
                Spacer()
                if isBusy {
                    Button("Cancel", role: .cancel) { cancelActiveTask() }
                }
                Button("Done") {
                    cancelActiveTask()
                    dismiss()
                }
            }
            .padding()
            Divider()
            Form {
                Section("Screen snapshot") {
                    if let snapshot {
                        Image(nsImage: snapshot)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 120)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        Label("Waiting for the screen — tap Recapture once it's live.", systemImage: "hourglass")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button { captureScreen() } label: { Label("Recapture screen", systemImage: "arrow.clockwise") }
                }

                if let reason = aiUnavailableReason {
                    Section("On-device AI") {
                        Label(reason, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("Read text on the screen") {
                    Button { recognize() } label: {
                        row("Read screen text", system: "text.viewfinder", busy: isRecognizing, busyLabel: "Reading…")
                    }
                    .disabled(isBusy || snapshotCG == nil)
                    if !ocrText.isEmpty {
                        ScrollView {
                            Text(ocrText)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 130)
                        HStack {
                            Button { copyToPasteboard(ocrText) } label: { Label("Copy all", systemImage: "doc.on.doc") }
                            if #available(macOS 15.0, *) {
                                Button {
                                    textToTranslate = ocrText
                                    showsTranslation = true
                                } label: {
                                    Label("Translate…", systemImage: "translate")
                                }
                            }
                        }
                    }
                }

                Section("Ask about this screen") {
                    TextField("e.g. What does this error mean?", text: $question)
                    Button { ask() } label: {
                        row("Ask", system: "sparkles", busy: isAsking, busyLabel: "Thinking…")
                    }
                    .disabled(isBusy || snapshotCG == nil || aiUnavailableReason != nil
                              || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !answer.isEmpty {
                        Text(answer).textSelection(.enabled)
                        HStack {
                            Text("On-device · Apple Intelligence").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            if #available(macOS 15.0, *) {
                                Button("Translate…") {
                                    textToTranslate = answer
                                    showsTranslation = true
                                }
                                .font(.caption)
                            }
                        }
                    }
                }

                Section("Automate — review before it runs") {
                    TextField("e.g. type my email then press enter", text: $instruction)
                    Button { makePlan() } label: {
                        row("Plan steps", system: "wand.and.stars", busy: isPlanning, busyLabel: "Planning…")
                    }
                    .disabled(isBusy || aiUnavailableReason != nil
                              || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    ForEach(plan) { step in
                        Label(step.display, systemImage: step.kind == .type ? "text.cursor" : "command").font(.footnote)
                    }
                    if !canRunPlan(), let message = readinessMessage() {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if !plan.isEmpty {
                        HStack {
                            Button(role: .destructive) { runPlan() } label: {
                                row("Run on Mac", system: "play.fill", busy: isRunningPlan, busyLabel: "Running…")
                            }
                            .disabled(isBusy || !canRunPlan())
                            Button("Clear") { plan = [] }
                                .disabled(isRunningPlan)
                        }
                    }
                    if !planError.isEmpty {
                        Text(planError).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 480, height: 640)
        .onAppear { captureScreen() }
        .onDisappear { cancelActiveTask() }
        .modifier(MacScreenAITranslationModifier(isPresented: $showsTranslation, text: textToTranslate))
    }

    private func cancelActiveTask() {
        taskGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        isRecognizing = false
        isAsking = false
        isPlanning = false
        isRunningPlan = false
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func row(_ title: String, system: String, busy: Bool, busyLabel: String) -> some View {
        HStack {
            Label(busy ? busyLabel : title, systemImage: system)
            if busy { Spacer(); ProgressView().controlSize(.small) }
        }
    }

    private func captureScreen() {
        guard let source = frameSource() else { return }
        let cgImage: CGImage?
        switch source {
        case .image(let image):
            cgImage = image
        case .pixelBuffer(let pixelBuffer):
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            cgImage = Self.ciContext.createCGImage(ciImage, from: ciImage.extent)
        }
        guard let cg = cgImage else { return }
        snapshotCG = cg
        snapshot = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private func recognize() {
        guard let image = snapshotCG else { return }
        cancelActiveTask()
        let generation = taskGeneration
        isRecognizing = true
        ocrText = ""
        activeTask = Task {
            let text = await ScreenTextRecognizer.recognizeText(in: image)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard taskGeneration == generation else { return }
                ocrText = text.isEmpty ? "No text found on this screen." : text
                isRecognizing = false
                activeTask = nil
            }
        }
    }

    private func ask() {
        guard let image = snapshotCG else { return }
        cancelActiveTask()
        let generation = taskGeneration
        let q = question
        isAsking = true
        answer = ""
        activeTask = Task {
            let result = await ScreenExplainer.answer(question: q, about: image)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard taskGeneration == generation else { return }
                answer = result?.text ?? "Couldn’t answer that — the on-device model didn’t respond. Try again."
                isAsking = false
                activeTask = nil
            }
        }
    }

    private func makePlan() {
        cancelActiveTask()
        let generation = taskGeneration
        let text = instruction
        isPlanning = true
        plan = []
        planError = ""
        activeTask = Task {
            let steps = await RemoteActionPlanner.plan(instruction: text)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard taskGeneration == generation else { return }
                isPlanning = false
                activeTask = nil
                if steps.isEmpty { planError = "Couldn’t build a plan from that. Try rephrasing it as simple steps." }
                else { plan = steps }
            }
        }
    }

    private func runPlan() {
        guard canRunPlan() else {
            planError = readinessMessage() ?? "Remote control is not ready right now."
            return
        }
        cancelActiveTask()
        let generation = taskGeneration
        let steps = plan
        plan = []
        instruction = ""
        planError = ""
        isRunningPlan = true
        activeTask = Task {
            defer {
                Task { @MainActor in
                    guard taskGeneration == generation else { return }
                    isRunningPlan = false
                    activeTask = nil
                }
            }
            for step in steps {
                guard !Task.isCancelled, canRunPlan() else { break }
                switch step.kind {
                case .type:
                    onSendText(step.value)
                case .key:
                    guard let code = MacScreenAIKeyMapping.keyCode(for: step.value) else {
                        await MainActor.run {
                            guard taskGeneration == generation else { return }
                            planError = "Skipped unsupported key “\(step.value)”."
                        }
                        continue
                    }
                    onSendKey(code)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
}

private struct MacScreenAITranslationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let text: String

    @ViewBuilder
    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            content.translationPresentation(isPresented: $isPresented, text: text)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
