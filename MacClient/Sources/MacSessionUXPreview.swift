#if DEBUG
import AppKit
import SwiftUI
import SharedModels
import SharedUtilities

/// Local, network-free manual regression fixture. Enabled only in a copied Debug
/// app with VampUXAudit=true in its Info.plist; never present in Release builds.
struct MacSessionUXPreview: View {
    let environment: ClientAppEnvironment
    @StateObject private var input = MacPreviewInput()
    @State private var viewOnly = false
    @State private var isCompactToolbar = true
    @State private var receiving = true
    @State private var focused = false
    @State private var showsStats = true
    @State private var showsHelp = false
    @State private var localText = "Local field"
    @State private var display = 0
    @State private var preferences = MacConnectionPreferences()
    @State private var lastTool = "None"
    /// Launch arguments: `-VampPreviewName "MacBook Pro"`, `-VampPreviewShows terminal|markup|pip`.
    private let name = UserDefaults.standard.string(forKey: "VampPreviewName") ?? "Design Studio — Long Host Name"
    private let shows = UserDefaults.standard.string(forKey: "VampPreviewShows")
    @StateObject private var terminal = MacTerminalWorkspaceModel()
    @StateObject private var pictureInPicture = MacPictureInPictureController()
    @State private var strokes: [MacLocalMarkupStroke] = []
    @State private var ink = Color.red
    private var readiness: MacInputReadiness {
        .resolve(connected: true, locked: false, choosingApp: false,
                 receivingVideo: receiving, viewOnly: viewOnly)
    }
    private var actions: [MacSessionAction] {
        func action(_ id: String, _ title: String, _ symbol: String, _ section: MacSessionAction.Section,
                    _ short: String? = nil) -> MacSessionAction {
            .init(id: id, title: title, symbol: symbol, section: section, shortTitle: short,
                  enabled: receiving, perform: { lastTool = title })
        }
        return [
            action("quality", "Stream Quality…", "dial.high", .picture),
            action("pictureInPicture", "Picture in Picture", "pip.enter", .picture),
            action("laser", "Laser Pointer", "cursorarrow.rays", .picture),
            action("sendClipboard", "Send Clipboard", "doc.on.clipboard", .clipboard),
            action("fetchClipboard", "Get Clipboard", "clipboard", .clipboard),
            action("missionControl", "Mission Control", "macwindow.on.rectangle", .remoteMac),
            action("lockMac", "Lock", "lock", .remoteMac),
            action("screenshot", "Save Screenshot…", "camera", .picture, "Screenshot"),
            action("file", "Send Files…", "arrow.up.doc", .share, "Send Files"),
            action("terminal", "Open Terminal…", "terminal", .remoteMac, "Terminal"),
            action("screenAI", "Screen AI…", "sparkles", .picture, "Screen AI"),
            action("shareScreenshot", "Share Screenshot…", "square.and.arrow.up", .share)
        ]
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Local field", text: $localText)
                Toggle("Video available", isOn: $receiving)
            }.padding(12)
            ZStack {
                MacPreviewSurface(input: input, enabled: readiness.canSendInput,
                                  keepsDisplayShortcutsLocal: preferences.keepsDisplayShortcutsLocal,
                                  focusChanged: { focused = $0 })
                VStack(spacing: 12) {
                    MacKeyboardFocusHint(readiness: readiness, keyboardFocused: focused)
                    Spacer()
                    Text("Local keyboard test").font(.title)
                    Text("Arrow events: \(input.arrowEvents)").font(.title2)
                    Text("Position: \(input.x), \(input.y)")
                    Text("Last key: \(input.lastKey)")
                    Text("Keyboard: \(focused ? "remote surface" : "this Mac")")
                    Text("Tool: \(lastTool)")
                    Spacer()
                }.padding().foregroundStyle(.white).allowsHitTesting(false)
                if shows == "markup" {
                    MacLocalMarkupOverlay(strokes: $strokes, strokeColor: $ink, onDone: {})
                }
            }
        }
        .overlay { if shows == "terminal" { MacTerminalScreen(workspace: terminal) } }
        .onAppear {
            terminal.activate(sessionID: UUID(), send: { _ in })
            for title in ["Shell 1", "claude", "build logs"] { _ = terminal.openNewTab(title: title) }
            if shows == "pip" {
                pictureInPicture.present(renderer: VideoRendererViewModel(webRTCSessionManager: environment.webRTCSessionManager), title: name, sourceWindow: NSApp.windows.first)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .modifier(MacSessionWidthReader(isCompact: $isCompactToolbar))
        .toolbar { previewToolbar }
        .sheet(isPresented: $showsHelp) { MacKeyboardHelp(keepsDisplayShortcutsLocal: $preferences.keepsDisplayShortcutsLocal) }
        .background(MacClientWindowConfigurator(extendsUnderTitleBar: false, hidesNativeTitle: true))
        .navigationTitle("Design Studio — Vamp Control")
        .preferredColorScheme(.dark)
        .tint(MacBrand.accent)
    }

    private var previewToolbar: some ToolbarContent {
        MacSessionBar(
            hostName: name, tone: receiving ? .live : .attention,
            status: receiving ? (showsStats ? "60 fps · 8 ms" : "") : "Waiting for video",
            details: MacConnectionDetails(hostName: name, transportConnected: true,
                receivingVideo: receiving, readout: "60 fps · 8 ms · 20 Mb/s", readiness: readiness, keyboardFocused: focused,
                unavailable: ["Clipboard", "File transfer", "Terminal", "Remote audio"]),
            sourceTitle: "Desktop", sourceSymbol: "display",
            displayModeRaw: $preferences.displayModeRaw, viewOnly: $viewOnly,
            showsStats: $showsStats, quickActionID: $preferences.quickActionID,
            actions: actions, canSendInput: readiness.canSendInput,
            sendKey: { input.note(keyCode: $0.keyCode) }, showKeyboardHelp: { showsHelp = true },
            isCompact: isCompactToolbar, onEnd: { receiving = false }
        ) {
            Section("Displays") {
                ForEach(Array(["Built-in Display", "Studio Display"].enumerated()), id: \.offset) { index, title in
                    Toggle(isOn: Binding(get: { display == index }, set: { _ in display = index })) {
                        Label(title, systemImage: "display")
                        Text(verbatim: "5120 × 2880")
                    }
                }
            }
            Section("App Window") {
                Button {} label: { Label("Choose an App…", systemImage: "macwindow") }
            }
        }
    }
}

@MainActor
private final class MacPreviewInput: ObservableObject, MacRemoteInputHandling {
    var isEnabled = true
    @Published var arrowEvents = 0
    @Published var x = 0
    @Published var y = 0
    @Published var lastKey = "None"
    func updateViewGeometry(size: CGSize, pixelScale: Double) {}
    func updateDisplayMode(_ displayMode: DisplayMappingEngine.DisplayMode) {}
    func containsRemoteContent(_ point: CGPoint) -> Bool { true }
    func remoteContentRect(in viewSize: CGSize) -> CGRect? { CGRect(origin: .zero, size: viewSize) }
    func pointerMoved(to viewPoint: CGPoint) {}
    func pointerButton(_ button: MouseButton, action: ButtonAction, at viewPoint: CGPoint) {}
    func scrolled(deltaX: Double, deltaY: Double, isPrecise: Bool) {}
    func keyEvent(_ event: NSEvent, action: KeyAction) {
        guard isEnabled, action == .down else { return }
        note(keyCode: event.keyCode)
    }
    func note(keyCode: UInt16) {
        lastKey = "\(keyCode) / \(MacAssistantKeyMapping.name(for: keyCode) ?? "text")"
        guard (123...126).contains(keyCode) else { return }
        arrowEvents += 1
        if keyCode == 123 { x -= 1 }
        if keyCode == 124 { x += 1 }
        if keyCode == 125 { y += 1 }
        if keyCode == 126 { y -= 1 }
    }
}

private struct MacPreviewSurface: NSViewRepresentable {
    let input: MacPreviewInput
    let enabled: Bool
    let keepsDisplayShortcutsLocal: Bool
    let focusChanged: (Bool) -> Void
    func makeNSView(context: Context) -> RemoteStreamNSView {
        let view = RemoteStreamNSView()
        configure(view)
        return view
    }
    func updateNSView(_ view: RemoteStreamNSView, context: Context) { configure(view) }
    private func configure(_ view: RemoteStreamNSView) {
        view.input = input
        view.usesLocalCursor = true
        view.isInputEnabled = enabled
        view.keepsDisplayShortcutsLocal = keepsDisplayShortcutsLocal
        view.onKeyboardFocusChange = focusChanged
        input.isEnabled = enabled
    }
    static func dismantleNSView(_ view: RemoteStreamNSView, coordinator: ()) { view.stopInputCapture() }
}
#endif
