import AppKit
import Combine
import SharedProtocol
import SwiftTerm
import SwiftUI
import TransportWebRTC

/// Represents one persistent remote terminal tab owned by `MacTerminalWorkspaceModel`.
@MainActor
final class MacTerminalTab: Identifiable, ObservableObject {
    let id: UUID
    let session: ClientTerminalSessionManager
    @Published var title: String
    @Published var cols: UInt16
    @Published var rows: UInt16
    @Published var workspacePath: String?
    @Published var isDetached: Bool
    private var cancellable: AnyCancellable?

    init(
        id: UUID = UUID(),
        title: String = "Shell",
        cols: UInt16 = 80,
        rows: UInt16 = 24,
        workspacePath: String? = nil,
        isDetached: Bool = false
    ) {
        self.id = id
        self.session = ClientTerminalSessionManager()
        self.title = title
        self.cols = max(20, cols)
        self.rows = max(5, rows)
        self.workspacePath = workspacePath
        self.isDetached = isDetached
        // Propagate inner session state changes to observers.
        self.cancellable = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var isOpenOrOpening: Bool {
        switch session.state {
        case .open, .opening: return true
        default: return false
        }
    }
}

/// Multi-tab persistent Terminal Mode coordinator.
///
/// Follows the persistent-sessions contract: dismissing Terminal Mode **detaches**
/// the UI without closing remote PTYs. Explicit teardown happens only when the user
/// clicks Close Tab (or disables Terminal Mode / quits the host). Reopening requests
/// `SESSION_SYNC_REQUEST` and reattaches to matching host terminals by stable ID.
@MainActor
final class MacTerminalWorkspaceModel: ObservableObject {
    @Published private(set) var tabs: [MacTerminalTab] = []
    @Published var selectedTabID: UUID?
    @Published var showingControlRoom = false
    @Published private(set) var lastJournalSequence: UInt64 = 0
    @Published private(set) var journalEvents: [SessionSyncEventMessage] = []
    @Published private(set) var sessionSnapshotState: String = "idle"
    @Published var measuredCols: UInt16 = 80
    @Published var measuredRows: UInt16 = 24

    private var sessionID: UUID?
    private var sendEnvelope: ((DataChannelEnvelope) throws -> Void)?
    private var tabCancellables: [UUID: AnyCancellable] = [:]
    private let maxRetainedJournalEvents = 200
    private var nextTabNumber = 1

    private func nextShellTitle() -> String {
        let title = "Shell \(nextTabNumber)"
        nextTabNumber += 1
        return title
    }

    func activate(sessionID: UUID, send: @escaping (DataChannelEnvelope) throws -> Void) {
        let sameSession = self.sessionID == sessionID
        self.sessionID = sessionID
        self.sendEnvelope = send
        if !sameSession {
            lastJournalSequence = 0
            journalEvents.removeAll()
            sessionSnapshotState = "connected"
            for tab in tabs {
                tab.session.activate(sessionID: sessionID, send: send)
            }
        } else {
            // Reattach any existing tabs without sending a polite close.
            for tab in tabs where !tab.isOpenOrOpening && tab.session.terminalID != nil {
                tab.isDetached = false
                tab.session.reattach(sessionID: sessionID, send: send)
            }
        }
        requestSessionSync()
    }

    func deactivate(notifyHost: Bool = false) {
        for tab in tabs {
            if notifyHost {
                tab.session.deactivate(notifyHost: true)
            } else {
                tab.session.suspendForReattach()
                tab.isDetached = true
            }
        }
        sessionID = nil
        sendEnvelope = nil
        if notifyHost {
            tabs.removeAll()
            tabCancellables.removeAll()
            selectedTabID = nil
            journalEvents.removeAll()
            lastJournalSequence = 0
            sessionSnapshotState = "idle"
            nextTabNumber = 1
        }
    }

    /// Dismissing the Terminal view detaches UI only; host PTYs stay alive.
    func detachForViewDismiss() {
        for tab in tabs {
            tab.isDetached = true
        }
    }

    /// Asks the host to bring the live GUI window for a Control Room entry (or
    /// the host app window) to the front. Returns false when there is no live
    /// channel, so the overview can fall back to the coordinator callback.
    @discardableResult
    func requestHostWindowFocus(terminalID: UUID? = nil) -> Bool {
        guard let sessionID, let sendEnvelope else { return false }
        let message = AgentWindowFocusRequestMessage(
            sessionID: sessionID,
            terminalID: terminalID,
            bundleIdentifier: nil
        )
        guard let envelope = try? DataChannelEnvelope.agentWindowFocusRequest(message) else { return false }
        do {
            try sendEnvelope(envelope)
            return true
        } catch {
            return false
        }
    }

    func ensureInitialTabAndSync() {
        requestSessionSync()
        if tabs.isEmpty {
            _ = openNewTab(cols: measuredCols, rows: measuredRows)
        } else if let selected = tabs.first(where: { $0.id == selectedTabID }) {
            selected.isDetached = false
            reattachIfNeeded(selected)
        } else if let first = tabs.first {
            selectedTabID = first.id
            first.isDetached = false
            reattachIfNeeded(first)
        }
    }

    @discardableResult
    func openNewTab(
        cols: UInt16? = nil,
        rows: UInt16? = nil,
        workingDirectory: String? = nil,
        title: String? = nil
    ) -> MacTerminalTab? {
        guard let sessionID, let sendEnvelope else { return nil }
        let useCols = max(20, cols ?? measuredCols)
        let useRows = max(5, rows ?? measuredRows)
        let label = title ?? nextShellTitle()
        let tab = MacTerminalTab(
            title: label,
            cols: useCols,
            rows: useRows,
            workspacePath: workingDirectory,
            isDetached: false
        )
        register(tab)
        tab.session.activate(sessionID: sessionID, send: sendEnvelope)
        _ = tab.session.open(cols: useCols, rows: useRows, workingDirectory: workingDirectory)
        selectedTabID = tab.id
        showingControlRoom = false
        return tab
    }

    /// Explicit per-tab teardown path: notifies the host to close the PTY and removes the tab.
    func closeTab(_ tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let tab = tabs.remove(at: index)
        tabCancellables.removeValue(forKey: tabID)?.cancel()
        tab.session.close(reason: "user-closed")
        if selectedTabID == tabID {
            selectedTabID = tabs.last?.id
            if selectedTabID == nil {
                showingControlRoom = true
            }
        }
    }

    func selectTab(_ tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        showingControlRoom = false
        selectedTabID = tabID
        tab.isDetached = false
        reattachIfNeeded(tab)
    }

    func requestSessionSync() {
        guard let sessionID, let sendEnvelope else { return }
        let message = SessionSyncRequestMessage(
            sessionID: sessionID,
            afterSequence: lastJournalSequence
        )
        if let envelope = try? DataChannelEnvelope.sessionSyncRequest(message) {
            try? sendEnvelope(envelope)
        }
    }

    func receiveSnapshot(_ snapshot: SessionSnapshotMessage) {
        guard snapshot.sessionID == sessionID, let sessionID, let sendEnvelope else { return }
        sessionSnapshotState = snapshot.sessionState
        // Advance only to the host's replay floor so replayed SessionSyncEventMessages
        // immediately following this snapshot are accepted and deduped in sequence order.
        if let floor = snapshot.replayFloorSequence, floor > lastJournalSequence {
            lastJournalSequence = floor
        }
        for remoteTerminal in snapshot.terminals where remoteTerminal.state != "reaped" {
            if let existing = tabs.first(where: { $0.session.terminalID == remoteTerminal.terminalID }) {
                existing.cols = remoteTerminal.cols
                existing.rows = remoteTerminal.rows
                existing.workspacePath = remoteTerminal.workspacePath
                if !existing.isOpenOrOpening {
                    existing.isDetached = true
                }
                continue
            }
            let shortName = remoteTerminal.workspacePath
                .map { URL(fileURLWithPath: $0).lastPathComponent }
                .flatMap { $0.isEmpty ? nil : $0 }
                ?? nextShellTitle()
            let tab = MacTerminalTab(
                title: shortName,
                cols: remoteTerminal.cols,
                rows: remoteTerminal.rows,
                workspacePath: remoteTerminal.workspacePath,
                isDetached: remoteTerminal.state == "detached"
            )
            register(tab)
            tab.session.activate(sessionID: sessionID, send: sendEnvelope)
            // Adopt the host's stable terminal ID: without it the tab is a ghost — it can
            // never reattachIfNeeded, and output/ready/close routing (keyed by terminalID)
            // silently ignores it after an app relaunch.
            tab.session.adoptHostTerminal(
                terminalID: remoteTerminal.terminalID,
                cols: remoteTerminal.cols,
                rows: remoteTerminal.rows
            )
            if selectedTabID == nil {
                selectedTabID = tab.id
                reattachIfNeeded(tab)
            }
        }
    }

    func receiveSyncEvent(_ event: SessionSyncEventMessage) {
        guard event.sessionID == sessionID else { return }
        // Strict monotonic sequence dedupe per persistent-sessions contract.
        guard event.journalSequence > lastJournalSequence else { return }
        lastJournalSequence = event.journalSequence
        journalEvents.append(event)
        if journalEvents.count > maxRetainedJournalEvents {
            journalEvents.removeFirst(journalEvents.count - maxRetainedJournalEvents)
        }
    }

    func receiveReady(_ message: TerminalReadyMessage) {
        if let tab = tabs.first(where: { $0.session.terminalID == message.terminalID }) {
            tab.isDetached = false
            _ = tab.session.receiveReady(message)
        }
    }

    func receiveOutput(_ message: TerminalOutputMessage) {
        if let tab = tabs.first(where: { $0.session.terminalID == message.terminalID }) {
            _ = tab.session.receiveOutput(message)
        }
    }

    func receiveClose(_ message: TerminalCloseMessage) {
        if let tab = tabs.first(where: { $0.session.terminalID == message.terminalID }) {
            _ = tab.session.receiveClose(message)
        }
    }

    private func reattachIfNeeded(_ tab: MacTerminalTab) {
        guard let sessionID, let sendEnvelope else { return }
        if !tab.isOpenOrOpening && tab.session.terminalID != nil {
            tab.session.reattach(sessionID: sessionID, send: sendEnvelope)
        }
    }

    private func register(_ tab: MacTerminalTab) {
        tabs.append(tab)
        tabCancellables[tab.id] = tab.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}

/// Full-window persistent multi-tab Terminal Mode with an Agent Control Room overview tab.
struct MacTerminalScreen: View {
    @ObservedObject var workspace: MacTerminalWorkspaceModel
    var clipboardEnabled: Bool? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var pendingOpenURL: URL?
    @State private var pendingCloseTab: MacTerminalTab?

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider().opacity(0.25)
            contentArea
        }
        .frame(minWidth: 740, minHeight: 460)
        .background(Color.black)
        .onAppear {
            workspace.ensureInitialTabAndSync()
        }
        .onDisappear {
            // Persistent-sessions contract: dismissing detaches the view without closing PTYs.
            workspace.detachForViewDismiss()
        }
        .alert(
            "Open link in browser?",
            isPresented: Binding(
                get: { pendingOpenURL != nil },
                set: { if !$0 { pendingOpenURL = nil } }
            ),
            presenting: pendingOpenURL
        ) { url in
            Button("Open") {
                NSWorkspace.shared.open(url)
                pendingOpenURL = nil
            }
            Button("Cancel", role: .cancel) { pendingOpenURL = nil }
        } message: { url in
            Text(url.absoluteString)
        }
        .confirmationDialog(
            "Close “\(pendingCloseTab?.title ?? "Terminal")”?",
            isPresented: Binding(
                get: { pendingCloseTab != nil },
                set: { if !$0 { pendingCloseTab = nil } }
            ),
            presenting: pendingCloseTab
        ) { tab in
            Button("Close Tab & Stop Shell", role: .destructive) {
                workspace.closeTab(tab.id)
                pendingCloseTab = nil
            }
            Button("Detach Only") {
                dismiss()
                pendingCloseTab = nil
            }
            Button("Cancel", role: .cancel) { pendingCloseTab = nil }
        } message: { _ in
            Text("Closing this tab terminates the remote shell. Dismissing the window leaves all shells running so you can reattach later.")
        }
    }

    private var tabBar: some View {
        HStack(spacing: 10) {
            barButton("Hide Terminal", symbol: "chevron.down", help: "Hide the terminal. Your shells keep running (⌘W)") {
                dismiss()
            }
            .keyboardShortcut("w", modifiers: .command)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    controlRoomTabButton
                    ForEach(workspace.tabs) { tab in
                        terminalTabButton(tab)
                    }
                }
                .padding(3)
                .background(.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
            }

            barButton("New Tab", symbol: "plus", help: "New terminal tab (⌘T)") {
                _ = workspace.openNewTab()
            }
            .keyboardShortcut("t", modifiers: .command)

            barButton("Refresh Sessions", symbol: "arrow.clockwise", help: "Refresh the sessions running on the remote Mac") {
                workspace.requestSessionSync()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
        .environment(\.colorScheme, .dark)
    }

    private func barButton(_ title: String, symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .macGlassSurface(in: Circle(), isInteractive: true)
        .help(help)
        .accessibilityLabel(title)
    }

    private var controlRoomTabButton: some View {
        let isSelected = workspace.showingControlRoom
        return Button {
            workspace.showingControlRoom = true
        } label: {
            Label("Control Room", systemImage: "square.grid.2x2")
                .font(.system(size: 12, weight: .medium))
                .modifier(MacTerminalTabChrome(isSelected: isSelected))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func terminalTabButton(_ tab: MacTerminalTab) -> some View {
        let isSelected = !workspace.showingControlRoom && workspace.selectedTabID == tab.id
        return HStack(spacing: 7) {
            Button {
                workspace.selectTab(tab.id)
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusColor(for: tab))
                        .frame(width: 6, height: 6)
                    Text(tab.title)
                        .font(MacBrand.mono(11.5))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(tab.title), \(statusText(for: tab))")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            Button {
                close(tab)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 16, height: 16)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Close tab and stop its shell")
            .accessibilityLabel("Close \(tab.title)")
        }
        .modifier(MacTerminalTabChrome(isSelected: isSelected))
        .contextMenu {
            Section("\(tab.title) · \(statusText(for: tab))") {
                Button {
                    workspace.selectTab(tab.id)
                } label: {
                    Label("Show", systemImage: "terminal")
                }
                Button(role: .destructive) {
                    close(tab)
                } label: {
                    Label("Close Tab…", systemImage: "xmark")
                }
            }
            .macMenuIcons()
        }
    }

    /// A running shell asks first; a finished one just closes.
    private func close(_ tab: MacTerminalTab) {
        if tab.isOpenOrOpening {
            pendingCloseTab = tab
        } else {
            workspace.closeTab(tab.id)
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        if workspace.showingControlRoom {
            controlRoomView
        } else if let selected = workspace.tabs.first(where: { $0.id == workspace.selectedTabID }) {
            VStack(spacing: 0) {
                MacSwiftTermView(
                    tab: selected,
                    clipboardEnabled: clipboardEnabled,
                    onMeasureSize: { cols, rows in
                        workspace.measuredCols = max(20, cols)
                        workspace.measuredRows = max(5, rows)
                    },
                    onOpenLink: { url in
                        pendingOpenURL = url
                    }
                )
                .id(selected.id)

                HStack {
                    Text(statusText(for: selected))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                    Spacer()
                    Text("\(selected.cols)×\(selected.rows)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color(white: 0.05))
            }
        } else {
            controlRoomView
        }
    }

    private var controlRoomView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Agent Control Room")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("Session state: \(workspace.sessionSnapshotState) · Journal seq \(workspace.lastJournalSequence)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    Spacer()
                    Button("New Shell Tab") {
                        _ = workspace.openNewTab()
                    }
                    .buttonStyle(.borderedProminent)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("AGENT CONTROL ROOM")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    AgentControlRoomOverview(
                        model: .shared,
                        onShowOnMac: { entry in
                            if !workspace.requestHostWindowFocus(terminalID: entry.id) {
                                AgentControlRoomModel.shared.onFocusHostWindow?(entry)
                            }
                        }
                    ) { entry in
                        if let tab = workspace.tabs.first(where: { $0.session.terminalID == entry.id }) {
                            workspace.selectTab(tab.id)
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 8) {
                    Text("ACTIVE & DETACHED TERMINALS")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    if workspace.tabs.isEmpty {
                        Text("No open terminals yet. Click New Shell Tab to start a persistent PTY.")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.65))
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        ForEach(workspace.tabs) { tab in
                            HStack(spacing: 12) {
                                Circle().fill(statusColor(for: tab)).frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.title)
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white)
                                    Text("\(statusText(for: tab)) · \(tab.cols)×\(tab.rows)\(tab.workspacePath.map { " · \($0)" } ?? "")")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.6))
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("Open") { workspace.selectTab(tab.id) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                Button("Close") {
                                    if tab.isOpenOrOpening { pendingCloseTab = tab }
                                    else { workspace.closeTab(tab.id) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("RECENT SEMANTIC EVENTS")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    if workspace.journalEvents.isEmpty {
                        Text("No journaled semantic events received for this session yet.")
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.6))
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        ForEach(Array(workspace.journalEvents.suffix(30).reversed()), id: \.journalSequence) { event in
                            HStack(spacing: 10) {
                                Text("#\(event.journalSequence)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(MacBrand.crimsonText)
                                Text(event.kind)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.88))
                                Spacer()
                                Text("\(event.payload.count) B")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(Color(white: 0.04))
    }

    private func statusColor(for tab: MacTerminalTab) -> SwiftUI.Color {
        switch tab.session.state {
        case .open: return MacBrand.live
        case .opening: return MacBrand.attention
        case .idle: return tab.isDetached ? MacBrand.attention : MacBrand.idle
        case .closed: return MacBrand.idle
        }
    }

    private func statusText(for tab: MacTerminalTab) -> String {
        switch tab.session.state {
        case .idle: return tab.isDetached ? "Detached" : "Idle"
        case .opening: return "Opening…"
        case .open: return "Connected"
        case .closed(let exitCode, _, let reason):
            if let reason, !reason.isEmpty { return "Closed — \(reason)" }
            if let exitCode { return "Closed — exit \(exitCode)" }
            return "Closed"
        }
    }
}

// MARK: - SwiftTerm bridge

/// Wraps SwiftTerm's AppKit `TerminalView` and stitches the emulator to the
/// shared session manager: emulator keystrokes → `sendInput`, host output →
/// `feed(byteArray:)`, layout changes → `requestResize`, safe title & link callbacks.
private struct MacSwiftTermView: NSViewRepresentable {
    @ObservedObject var tab: MacTerminalTab
    var clipboardEnabled: Bool?
    let onMeasureSize: (UInt16, UInt16) -> Void
    let onOpenLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, clipboardEnabled: clipboardEnabled, onMeasureSize: onMeasureSize, onOpenLink: onOpenLink)
    }

    func makeNSView(context: Context) -> TerminalView {
        let view = TerminalView()
        view.terminalDelegate = context.coordinator
        view.nativeForegroundColor = .white
        view.nativeBackgroundColor = .black
        context.coordinator.reset()
        return view
    }

    func updateNSView(_ nsView: TerminalView, context: Context) {
        context.coordinator.clipboardEnabled = clipboardEnabled
        context.coordinator.deliverPendingOutput(to: nsView)
        if let window = nsView.window, window.firstResponder !== nsView, !context.coordinator.hasFocused {
            window.makeFirstResponder(nsView)
            context.coordinator.hasFocused = true
        }
        let terminal = nsView.getTerminal()
        let cols = UInt16(clamping: max(20, terminal.cols))
        let rows = UInt16(clamping: max(5, terminal.rows))
        if (cols != tab.cols || rows != tab.rows),
           (cols != context.coordinator.lastMeasuredCols || rows != context.coordinator.lastMeasuredRows) {
            context.coordinator.lastMeasuredCols = cols
            context.coordinator.lastMeasuredRows = rows
            DispatchQueue.main.async {
                onMeasureSize(cols, rows)
            }
        }
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        private let tab: MacTerminalTab
        var clipboardEnabled: Bool?
        private let onMeasureSize: (UInt16, UInt16) -> Void
        private let onOpenLink: (URL) -> Void
        private var lastDeliveredSequence: UInt64 = 0
        private var lastTerminalID: UUID?
        var lastMeasuredCols: UInt16 = 0
        var lastMeasuredRows: UInt16 = 0
        var hasFocused = false

        init(
            tab: MacTerminalTab,
            clipboardEnabled: Bool?,
            onMeasureSize: @escaping (UInt16, UInt16) -> Void,
            onOpenLink: @escaping (URL) -> Void
        ) {
            self.tab = tab
            self.clipboardEnabled = clipboardEnabled
            self.onMeasureSize = onMeasureSize
            self.onOpenLink = onOpenLink
        }

        @MainActor
        func reset() {
            lastDeliveredSequence = 0
            lastTerminalID = tab.session.terminalID
            lastMeasuredCols = 0
            lastMeasuredRows = 0
            hasFocused = false
        }

        @MainActor
        func deliverPendingOutput(to view: TerminalView) {
            if tab.session.terminalID != lastTerminalID {
                lastTerminalID = tab.session.terminalID
                lastDeliveredSequence = 0
            }
            for message in tab.session.output where message.sequence > lastDeliveredSequence {
                let bytes = [UInt8](message.data)
                view.feed(byteArray: bytes[...])
                lastDeliveredSequence = message.sequence
            }
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let input = Data(data)
            let session = tab.session
            Task { @MainActor in session.sendInput(input) }
        }

        func scrolled(source: TerminalView, position: Double) { /* no-op */ }

        func setTerminalTitle(source: TerminalView, title: String) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            Task { @MainActor [weak tab] in
                tab?.title = String(trimmed.prefix(48))
            }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            let cols = UInt16(clamping: max(1, newCols))
            let rows = UInt16(clamping: max(1, newRows))
            let session = tab.session
            Task { @MainActor [weak tab] in
                tab?.cols = cols
                tab?.rows = rows
                onMeasureSize(cols, rows)
                session.requestResize(cols: cols, rows: rows)
            }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            Task { @MainActor [weak tab] in
                tab?.workspacePath = directory
            }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            guard MacDistributionPolicy.allowsRemoteChanges else { return }
            let allowed = clipboardEnabled
                ?? (UserDefaults.standard.object(forKey: "client.clipboard.enabled") as? Bool ?? true)
            guard allowed,
                  content.count <= 100_000,
                  let text = String(data: content, encoding: .utf8) else { return }
            Task { @MainActor in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }

        func bell(source: TerminalView) {
            NSSound.beep()
        }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { return }
            Task { @MainActor in
                onOpenLink(url)
            }
        }

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) { /* no-op */ }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) { /* no-op */ }
    }
}

/// The capsule a terminal tab sits in; the selected one is raised, like the home tabs.
private struct MacTerminalTabChrome: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.68))
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background {
                if isSelected {
                    Capsule().fill(.white.opacity(0.16))
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                }
            }
            .contentShape(Capsule())
    }
}
