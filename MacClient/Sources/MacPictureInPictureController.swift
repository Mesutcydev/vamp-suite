import AppKit
import AVFoundation
import Combine
import CoreMedia
import SharedModels
import SwiftUI

/// Floating Picture-in-Picture panel for the macOS Control client.
///
/// The panel hosts a read-only copy of the active remote stream: a small
/// always-on-top `NSPanel` whose content view subscribes to the active
/// `VideoRendererViewModel`'s `framePublisher` and presents frames through its own
/// `AVSampleBufferDisplayLayer`. The main session window keeps rendering and
/// receiving input independently, and the panel never sends anything to the host.
///
/// Local presentation only, so it is available in both the direct-download and
/// Mac App Store editions with no distribution gating. Closing the panel, returning
/// to the session window, ending the session, or tearing down the session view
/// dismisses it.
@MainActor
final class MacPictureInPictureController: NSObject, ObservableObject {
    /// Mirrors whether the floating panel is on screen.
    @Published private(set) var isActive = false

    private var panel: NSPanel?
    private var hostingView: NSHostingView<MacPictureInPictureRootView>?
    private weak var sourceWindow: NSWindow?
    private var renderer: VideoRendererViewModel?
    private var panelTitle = ""
    private var closeObserver: NSObjectProtocol?

    private static let minimumSize = NSSize(width: 220, height: 140)
    private static let preferredWidth: CGFloat = 360

    // MARK: - Presentation

    /// Brings up the floating panel (or retargets it if already visible).
    func present(renderer: VideoRendererViewModel, title: String, sourceWindow: NSWindow?) {
        if isActive {
            updateRenderer(renderer, title: title)
            return
        }

        self.renderer = renderer
        self.panelTitle = title
        // Prefer the window that owns the session; ignore our own panel if it were
        // somehow reported as key.
        if let sourceWindow, sourceWindow !== panel {
            self.sourceWindow = sourceWindow
        } else {
            self.sourceWindow = nil
        }

        let size = Self.panelSize(aspect: Self.aspectRatio(for: renderer.frameSize))
        let frame = Self.initialFrame(size: size, near: self.sourceWindow)

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .black
        panel.hasShadow = true
        panel.minSize = Self.minimumSize
        panel.setFrame(frame, display: false)
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true

        let hosting = NSHostingView(rootView: makeRootView(renderer: renderer))
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        hostingView = hosting
        self.panel = panel

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self,
                      let closing = notification.object as? NSWindow,
                      closing === self.panel else { return }
                self.handlePanelClosed()
            }
        }

        isActive = true
        panel.orderFrontRegardless()
    }

    /// Dismisses the floating panel. Safe to call repeatedly and when inactive.
    func close() {
        guard let panel else {
            if isActive { isActive = false }
            cleanup()
            return
        }
        panel.close()
    }

    /// Keeps an already-visible panel pointed at whichever renderer is currently
    /// active (for example after multi-display focus changes).
    func updateRenderer(_ renderer: VideoRendererViewModel, title: String) {
        self.renderer = renderer
        if !title.isEmpty {
            panelTitle = title
            panel?.title = title
        }
        guard isActive else { return }
        hostingView?.rootView = makeRootView(renderer: renderer)
    }

    // MARK: - Controls

    private func returnToSourceWindow() {
        let target = sourceWindow
        close()
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        target?.makeKeyAndOrderFront(nil)
    }

    private func handlePanelClosed() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        panel = nil
        hostingView = nil
        renderer = nil
        sourceWindow = nil
        if isActive { isActive = false }
    }

    private func cleanup() {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
            self.closeObserver = nil
        }
        panel = nil
        hostingView = nil
        renderer = nil
        sourceWindow = nil
    }

    private func makeRootView(renderer: VideoRendererViewModel) -> MacPictureInPictureRootView {
        MacPictureInPictureRootView(
            renderer: renderer,
            title: panelTitle,
            onReturnToWindow: { [weak self] in self?.returnToSourceWindow() },
            onClose: { [weak self] in self?.close() }
        )
    }

    // MARK: - Geometry

    private static func aspectRatio(for frameSize: DesktopSize?) -> CGFloat {
        guard let frameSize, frameSize.width > 0, frameSize.height > 0 else {
            return 16.0 / 10.0
        }
        return CGFloat(frameSize.width / frameSize.height)
    }

    private static func panelSize(aspect: CGFloat) -> NSSize {
        let width = preferredWidth
        let height = min(max(width / max(aspect, 0.2), 160), 460)
        return NSSize(width: width, height: height)
    }

    private static func initialFrame(size: NSSize, near sourceWindow: NSWindow?) -> NSRect {
        let screen = sourceWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 16
        let x = max(visible.minX + margin, visible.maxX - size.width - margin)
        let y = visible.minY + margin
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }
}

// MARK: - SwiftUI content

/// Read-only panel content: the live stream plus two local controls.
private struct MacPictureInPictureRootView: View {
    let renderer: VideoRendererViewModel
    let title: String
    let onReturnToWindow: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            MacPictureInPictureStreamView(renderer: renderer)
            controls
                .padding(8)
        }
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
    }

    private var controls: some View {
        HStack(spacing: 2) {
            Button(action: onReturnToWindow) {
                Image(systemName: "pip.exit")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Return to session window")
            .accessibilityLabel("Return to session window")

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 26, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close Picture in Picture")
            .accessibilityLabel("Close Picture in Picture")
        }
        .foregroundStyle(.white)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
        }
    }
}

// MARK: - Video surface

/// Subscribes to the active renderer's frame stream and feeds a private
/// `AVSampleBufferDisplayLayer`. Read-only and hit-test transparent, so drags on
/// the picture move the panel and clicks never reach the remote session.
private struct MacPictureInPictureStreamView: NSViewRepresentable {
    let renderer: VideoRendererViewModel

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PiPStreamNSView {
        let view = PiPStreamNSView()
        syncRendererSubscription(renderer, in: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ nsView: PiPStreamNSView, context: Context) {
        syncRendererSubscription(renderer, in: nsView, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ nsView: PiPStreamNSView, coordinator: Coordinator) {
        coordinator.cancellable?.cancel()
        coordinator.cancellable = nil
        coordinator.subscribedRendererID = nil
        nsView.display(pixelBuffer: nil)
    }

    private func syncRendererSubscription(
        _ renderer: VideoRendererViewModel,
        in view: PiPStreamNSView,
        coordinator: Coordinator
    ) {
        let id = ObjectIdentifier(renderer)
        guard coordinator.subscribedRendererID != id else { return }
        coordinator.cancellable?.cancel()
        coordinator.subscribedRendererID = id
        coordinator.cancellable = renderer.framePublisher
            .sink { [weak view] buffer in view?.display(pixelBuffer: buffer) }
        // Show the latest frame immediately so the panel never opens black while
        // waiting for the next decoded frame.
        view.display(pixelBuffer: renderer.latestPixelBuffer)
    }

    final class Coordinator {
        var cancellable: AnyCancellable?
        var subscribedRendererID: ObjectIdentifier?
    }
}

/// Layer-backed view whose backing sublayer is an `AVSampleBufferDisplayLayer`.
/// Purely a display surface: no input capture, no cursor management.
private final class PiPStreamNSView: NSView {
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var formatDescription: CMVideoFormatDescription?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.frame = bounds
        VideoLayerPresenter.configureControlTimebase(for: displayLayer)
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Let clicks and drags fall through to the panel's window background.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard displayLayer.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        displayLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    func display(pixelBuffer: CVPixelBuffer?) {
        guard let pixelBuffer else {
            VideoLayerPresenter.clear(displayLayer)
            formatDescription = nil
            return
        }
        VideoLayerPresenter.present(pixelBuffer, in: displayLayer, formatDescription: &formatDescription)
    }
}
