import AppKit
import ScreenSharingRFB
import SharedModels
import SwiftUI

/// Holds an active macOS Screen Sharing (RFB / VNC) session for `MacShellView`.
@MainActor
final class MacScreenSharingSessionModel: ObservableObject {
    @Published private(set) var activeHost: SavedScreenSharingHost?
    @Published private(set) var tunnelStatus: String?
    @Published private(set) var tunnelError: String?
    let rfbSession = RFBClientSession()
    let library = ScreenSharingLibraryViewModel()

    private var tunnelForwarder: SSHTunnelForwarder?

    var isConnectedOrConnecting: Bool {
        activeHost != nil
    }

    func connect(host: SavedScreenSharingHost, password: String) {
        disconnect()
        let saved = library.saveHost(host, password: password)
        activeHost = saved
        tunnelError = nil
        tunnelStatus = nil

        let target = library.resolvedConnectTarget(for: saved)
        let credentials = RFBCredentials(authMode: saved.authMode, username: saved.username, password: password)

        rfbSession.onRemoteClipboard = { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        if let tunnel = saved.sshTunnel, tunnel.enabled {
            tunnelStatus = "Opening SSH tunnel to \(tunnel.sshHost)…"
            let sshPassword = SSHTunnelKeyStore.loadSSHPassword(for: saved.id)
            let forwarder = SSHTunnelForwarder(config: tunnel, sshPassword: sshPassword)
            self.tunnelForwarder = forwarder
            Task { [weak self] in
                guard let self else { return }
                do {
                    let localPort = try await forwarder.start()
                    self.tunnelStatus = nil
                    self.rfbSession.connect(
                        host: "127.0.0.1",
                        port: localPort,
                        credentials: credentials,
                        viewOnly: saved.viewOnly
                    )
                    self.library.markConnected(saved.id)
                } catch {
                    self.tunnelStatus = nil
                    self.tunnelError = error.localizedDescription
                    forwarder.stop()
                    self.tunnelForwarder = nil
                }
            }
        } else {
            rfbSession.connect(
                host: target.hostname,
                port: target.port,
                credentials: credentials,
                viewOnly: saved.viewOnly
            )
            library.markConnected(saved.id)
        }
    }

    func disconnect() {
        rfbSession.disconnect()
        tunnelForwarder?.stop()
        tunnelForwarder = nil
        tunnelStatus = nil
        tunnelError = nil
        activeHost = nil
    }
}

/// Native macOS interactive RFB / Screen Sharing canvas forwarding pointer, scroll, and keyboard events.
struct MacRFBCanvasView: NSViewRepresentable {
    @ObservedObject var session: RFBClientSession

    func makeNSView(context: Context) -> InteractiveRFBNSView {
        let view = InteractiveRFBNSView()
        view.session = session
        return view
    }

    func updateNSView(_ nsView: InteractiveRFBNSView, context: Context) {
        nsView.session = session
        nsView.updateFrame(session.latestFrame)
    }

    final class InteractiveRFBNSView: NSView {
        weak var session: RFBClientSession?
        private var trackingArea: NSTrackingArea?

        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.contentsGravity = .resizeAspect
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        func updateFrame(_ image: CGImage?) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = image
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        private func normalizedPoint(for event: NSEvent) -> (Double, Double)? {
            guard let session else { return nil }
            let visible = session.visibleDesktopRect.size
            guard visible.width > 0, visible.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }

            let scale = min(bounds.width / visible.width, bounds.height / visible.height)
            let drawW = visible.width * scale
            let drawH = visible.height * scale
            let originX = (bounds.width - drawW) / 2
            let originY = (bounds.height - drawH) / 2

            let pt = convert(event.locationInWindow, from: nil)
            let nx = (pt.x - originX) / drawW
            let ny = (pt.y - originY) / drawH
            return (min(max(Double(nx), 0), 1), min(max(Double(ny), 0), 1))
        }

        override func mouseMoved(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: RFBMouseButtonMask.left)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: RFBMouseButtonMask.left)
        }

        override func mouseUp(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: 0)
        }

        override func rightMouseDown(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: RFBMouseButtonMask.right)
        }

        override func rightMouseUp(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: 0)
        }

        override func otherMouseDown(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: RFBMouseButtonMask.middle)
        }

        override func otherMouseUp(with event: NSEvent) {
            guard let (x, y) = normalizedPoint(for: event) else { return }
            session?.sendPointerNormalized(x: x, y: y, buttonMask: 0)
        }

        override func scrollWheel(with event: NSEvent) {
            session?.sendScroll(deltaX: Double(event.scrollingDeltaX) * 0.2, deltaY: Double(event.scrollingDeltaY) * 0.2)
        }

        override func keyDown(with event: NSEvent) {
            session?.sendMacKey(
                keyCode: event.keyCode,
                action: .down,
                modifiers: keyboardModifiers(from: event.modifierFlags)
            )
        }

        override func keyUp(with event: NSEvent) {
            session?.sendMacKey(
                keyCode: event.keyCode,
                action: .up,
                modifiers: keyboardModifiers(from: event.modifierFlags)
            )
        }

        private func keyboardModifiers(from flags: NSEvent.ModifierFlags) -> KeyboardModifierFlags {
            var mods: KeyboardModifierFlags = []
            if flags.contains(.shift) { mods.insert(.shift) }
            if flags.contains(.control) { mods.insert(.control) }
            if flags.contains(.option) { mods.insert(.option) }
            if flags.contains(.command) { mods.insert(.command) }
            return mods
        }
    }
}

/// Full-window macOS Screen Sharing session view.
struct MacScreenSharingRemoteView: View {
    @ObservedObject var model: MacScreenSharingSessionModel
    @ObservedObject private var session: RFBClientSession

    init(model: MacScreenSharingSessionModel) {
        self.model = model
        self.session = model.rfbSession
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if case .connected = session.state {
                MacRFBCanvasView(session: session)
            } else {
                statusOverlay
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.disconnect()
                } label: {
                    Label("Disconnect", systemImage: "chevron.left")
                }
            }
            ToolbarItem(placement: .principal) {
                HStack(spacing: 8) {
                    Text(model.activeHost?.displayName ?? "Screen Sharing")
                        .font(.headline)
                    if session.stats.width > 0 {
                        Text("\(session.stats.width)×\(session.stats.height) · \(Int(session.stats.fps.rounded())) fps")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if session.screens.count > 1 {
                ToolbarItem(placement: .automatic) {
                    Menu("Displays") {
                        Button("All Displays") { session.selectScreen(nil) }
                        ForEach(Array(session.screens.enumerated()), id: \.element.id) { idx, screen in
                            Button("Display \(idx + 1)") { session.selectScreen(screen.id) }
                        }
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                        session.sendClipboard(text)
                    }
                } label: {
                    Label("Send Clipboard", systemImage: "doc.on.clipboard")
                }
                .help("Send this Mac's clipboard to the remote Mac")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.isViewOnly.toggle()
                } label: {
                    Label(session.isViewOnly ? "View Only" : "Control Active",
                          systemImage: session.isViewOnly ? "eye" : "cursorarrow.click")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.requestFullRefresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
        }
    }

    private var statusOverlay: some View {
        VStack(spacing: 14) {
            if let error = model.tunnelError {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.orange)
                Text("SSH Tunnel Failed").font(.headline)
                Text(error).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                Button("Back to Macs") { model.disconnect() }
            } else if case .failed(let message) = session.state {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.orange)
                Text("Couldn’t connect to \(model.activeHost?.displayName ?? "Mac")").font(.headline)
                Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                Button("Back to Macs") { model.disconnect() }
            } else {
                ProgressView()
                Text(model.tunnelStatus ?? (session.state == .authenticating ? "Signing in to Screen Sharing…" : "Connecting to Screen Sharing…"))
                    .font(.headline)
                Button("Cancel") { model.disconnect() }
            }
        }
        .padding(28)
    }
}

/// Sheet in Vamp Control macOS for connecting to built-in macOS Screen Sharing / VNC Macs.
struct MacScreenSharingConnectSheet: View {
    @ObservedObject var model: MacScreenSharingSessionModel
    let allowsNewSession: () -> Bool
    let onSessionBlocked: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var displayName = ""
    @State private var bonjourServiceName: String?
    @State private var authMode: RFBAuthMode = .macAccount
    @State private var username = ""
    @State private var password = ""
    @State private var rememberPassword = true
    @State private var useSSHTunnel = false
    @State private var sshHost = ""
    @State private var sshPort = "22"
    @State private var sshUsername = ""
    @State private var copiedSSHKey = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS Screen Sharing")
                        .font(.title3.weight(.semibold))
                    Text("Connect straight to any Mac with Screen Sharing turned on — no companion app needed.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }
            }

            if !model.library.savedHosts.isEmpty || !model.library.nearbyHosts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.library.savedHosts) { saved in
                            Button {
                                if !allowsNewSession() {
                                    dismiss()
                                    onSessionBlocked()
                                    return
                                }
                                let pw = model.library.savedPassword(for: saved.id) ?? ""
                                if !pw.isEmpty || saved.authMode == .none {
                                    dismiss()
                                    model.connect(host: saved, password: pw)
                                } else {
                                    address = saved.port == 5900 ? saved.hostname : "\(saved.hostname):\(saved.port)"
                                    displayName = saved.displayName
                                    username = saved.username
                                    authMode = saved.authMode
                                }
                            } label: {
                                Label(saved.displayName, systemImage: "display")
                            }
                            .buttonStyle(.bordered)
                        }
                        ForEach(model.library.unsavedNearbyHosts) { nearby in
                            Button {
                                address = nearby.port == 5900 ? nearby.connectHost : "\(nearby.connectHost):\(nearby.port)"
                                displayName = nearby.displayName
                                bonjourServiceName = nearby.displayName
                            } label: {
                                Label("\(nearby.displayName) (Nearby)", systemImage: "dot.radiowaves.left.and.right")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }

            Form {
                TextField("Address (IP, .local, or Tailscale)", text: $address)
                TextField("Display Name (optional)", text: $displayName)
                Picker("Authentication", selection: $authMode) {
                    Text("Mac Account").tag(RFBAuthMode.macAccount)
                    Text("VNC Password").tag(RFBAuthMode.vncPassword)
                    Text("None").tag(RFBAuthMode.none)
                }
                if authMode == .macAccount {
                    TextField("Mac Username", text: $username)
                }
                if authMode != .none {
                    SecureField(authMode == .macAccount ? "Mac Password" : "VNC Password", text: $password)
                    Toggle("Save password in Keychain", isOn: $rememberPassword)
                }
                Toggle("Connect over SSH Tunnel (Ed25519)", isOn: $useSSHTunnel)
                if useSSHTunnel {
                    TextField("SSH Host (blank = Mac address)", text: $sshHost)
                    TextField("SSH Username", text: $sshUsername)
                    TextField("SSH Port", text: $sshPort)
                    Button(copiedSSHKey ? "Public Key Copied ✓" : "Copy Vamp Control Public Key") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(SSHTunnelKeyStore.authorizedKeysLine(), forType: .string)
                        copiedSSHKey = true
                    }
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Connect") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { model.library.start() }
    }

    private func submit() {
        guard allowsNewSession() else {
            dismiss()
            onSessionBlocked()
            return
        }
        guard let parsed = SavedScreenSharingHost.parseAddress(address) else {
            errorMessage = "Enter a valid IP address, .local name, or Tailscale host."
            return
        }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parsed.hostname
            : displayName.trimmingCharacters(in: .whitespacesAndNewlines)

        let tunnel: SSHTunnelConfiguration? = useSSHTunnel ? SSHTunnelConfiguration(
            enabled: true,
            sshHost: sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? parsed.hostname : sshHost.trimmingCharacters(in: .whitespacesAndNewlines),
            sshPort: UInt16(sshPort) ?? 22,
            sshUsername: sshUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? username.trimmingCharacters(in: .whitespacesAndNewlines) : sshUsername.trimmingCharacters(in: .whitespacesAndNewlines),
            usePublicKeyAuth: true,
            remoteTargetHost: "127.0.0.1",
            remoteTargetPort: parsed.port
        ) : nil

        let host = SavedScreenSharingHost(
            displayName: name,
            hostname: parsed.hostname,
            port: parsed.port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: authMode,
            remembersPassword: rememberPassword,
            bonjourServiceName: bonjourServiceName,
            sshTunnel: tunnel
        )
        dismiss()
        model.connect(host: host, password: password)
    }
}
