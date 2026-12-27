import AppKit
import Combine
import OSLog

/// Owns the optional status item outside SwiftUI's scene graph. The icon is
/// resolved once, retained, and assigned once per status-item installation.
/// Observes unified active state across Vamp Sync, built-in Screen Sharing (RFB),
/// and Vamp Assistant transports.
@MainActor
final class MacMenuBarController: NSObject, ObservableObject {
    static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("main")

    private static func makeTemplateImage(accessibilityDescription: String) -> NSImage? {
        let image = NSImage(
            systemSymbolName: "display",
            accessibilityDescription: accessibilityDescription
        )
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        return image
    }

    private let logger = Logger(
        subsystem: "com.mesutcy.remotedesktop.client",
        category: "MenuBar"
    )
    private var statusItem: NSStatusItem?
    private weak var environment: ClientAppEnvironment?
    private weak var coordinator: ClientSessionCoordinator?
    private weak var assistant: MacAssistantSession?
    private weak var screenSharing: MacScreenSharingSessionModel?
    private var subscriptions = Set<AnyCancellable>()
    private var stateGate = MacMenuBarStateGate()
    private var currentHostName: String?
    private var isGateBlocked = false

    #if DEBUG
    private(set) var iconAssignmentCount = 0
    private(set) var effectiveSemanticUpdateCount = 0
    #endif

    func configure(
        environment: ClientAppEnvironment,
        assistant: MacAssistantSession? = nil,
        screenSharing: MacScreenSharingSessionModel? = nil
    ) {
        let sameRefs = self.environment === environment
            && self.assistant === assistant
            && self.screenSharing === screenSharing
        guard !sameRefs else { return }

        self.environment = environment
        self.coordinator = environment.sessionCoordinator
        self.assistant = assistant
        self.screenSharing = screenSharing
        subscriptions.removeAll()

        environment.sessionCoordinator.$phase
            .sink { [weak self] _ in self?.recomputeUnifiedState() }
            .store(in: &subscriptions)

        environment.sessionCoordinator.$connectedHostName
            .removeDuplicates()
            .sink { [weak self] _ in self?.recomputeUnifiedState() }
            .store(in: &subscriptions)

        assistant?.$connected
            .sink { [weak self] _ in self?.recomputeUnifiedState() }
            .store(in: &subscriptions)

        screenSharing?.$activeHost
            .sink { [weak self] _ in self?.recomputeUnifiedState() }
            .store(in: &subscriptions)

        screenSharing?.rfbSession.$state
            .sink { [weak self] _ in self?.recomputeUnifiedState() }
            .store(in: &subscriptions)

        recomputeUnifiedState()
    }

    /// Blocks menu-bar actions while Declared Age Range verification is pending or blocked.
    func setGateBlocked(_ blocked: Bool) {
        guard isGateBlocked != blocked else { return }
        isGateBlocked = blocked
        refreshTextOnly()
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            installIfNeeded()
        } else if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
            logger.debug("Status item removed")
        }
    }

    func apply(_ newState: MacMenuBarSemanticState) {
        guard stateGate.accept(newState) else { return }
        #if DEBUG
        effectiveSemanticUpdateCount += 1
        #endif
        refreshTextOnly()
        logger.debug("Semantic state changed")
    }

    static func semanticState(
        for phase: ClientSessionCoordinator.SessionPhase
    ) -> MacMenuBarSemanticState {
        switch phase {
        case .idle:
            return .disconnected
        case .connecting, .signalingConnected, .negotiating, .waitingForMedia:
            return .connecting
        case .receiving:
            return .connected
        case .error:
            return .warning
        }
    }

    private func recomputeUnifiedState() {
        let syncPhase = coordinator?.phase ?? .idle
        let syncState = Self.semanticState(for: syncPhase)

        let rfbHost = screenSharing?.activeHost
        let rfbState: MacMenuBarSemanticState = {
            guard rfbHost != nil, let rfb = screenSharing?.rfbSession else { return .disconnected }
            switch rfb.state {
            case .connected:
                return .connected
            case .failed:
                return .warning
            case .disconnected:
                return .disconnected
            default:
                return .connecting
            }
        }()

        let assistantSession = assistant?.connected
        let assistantState: MacMenuBarSemanticState = assistantSession != nil ? .connected : .disconnected

        let resolvedState: MacMenuBarSemanticState
        let resolvedHostName: String?
        if rfbHost != nil {
            resolvedState = rfbState
            resolvedHostName = rfbHost?.displayName
        } else if let assistantSession {
            resolvedState = assistantState
            resolvedHostName = assistantSession.displayName
        } else {
            resolvedState = syncState
            resolvedHostName = coordinator?.connectedHostName
        }

        let hostChanged = currentHostName != resolvedHostName
        currentHostName = resolvedHostName
        if !stateGate.accept(resolvedState) {
            if hostChanged { refreshTextOnly() }
            return
        }
        #if DEBUG
        effectiveSemanticUpdateCount += 1
        #endif
        refreshTextOnly()
        logger.debug("Semantic state changed")
    }

    private func installIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        guard let button = item.button else { return }
        button.image = Self.makeTemplateImage(accessibilityDescription: tooltip)
        button.imagePosition = .imageOnly
        #if DEBUG
        iconAssignmentCount += 1
        #endif
        item.menu = makeMenu()
        refreshTextOnly()
        logger.debug("Status item installed; icon assigned once")
    }

    private func refreshTextOnly() {
        guard let statusItem else { return }
        let currentTooltip = tooltip
        statusItem.button?.toolTip = currentTooltip
        statusItem.button?.image?.accessibilityDescription = currentTooltip
        statusItem.button?.setAccessibilityLabel(currentTooltip)
        if let status = statusItem.menu?.item(at: 0) {
            status.title = isGateBlocked ? "Vamp Control — Unavailable" : currentTooltip
        }
        statusItem.menu?.item(withTag: 1)?.isEnabled = !isGateBlocked
        let hasActiveConnection = stateGate.current != nil && stateGate.current != .disconnected
        statusItem.menu?.item(withTag: 2)?.isEnabled = !isGateBlocked && hasActiveConnection
    }

    private var tooltip: String {
        switch stateGate.current ?? .disconnected {
        case .disconnected:
            return "Vamp Control — Disconnected"
        case .connecting:
            if let currentHostName, !currentHostName.isEmpty {
                return "Vamp Control — Connecting to \(currentHostName)"
            }
            return "Vamp Control — Connecting"
        case .connected:
            if let currentHostName, !currentHostName.isEmpty {
                return "Vamp Control — Connected to \(currentHostName)"
            }
            return "Vamp Control — Connected"
        case .warning:
            return "Vamp Control — Attention Required"
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu(title: "Connection Controls")
        menu.autoenablesItems = false
        let status = NSMenuItem(title: tooltip, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let show = NSMenuItem(
            title: "Show Vamp Control",
            action: #selector(showApplication),
            keyEquivalent: ""
        )
        show.target = self
        show.tag = 1
        menu.addItem(show)

        let disconnect = NSMenuItem(
            title: "Disconnect",
            action: #selector(disconnectSession),
            keyEquivalent: ""
        )
        disconnect.target = self
        disconnect.tag = 2
        menu.addItem(disconnect)
        return menu
    }

    @objc private func showApplication() {
        guard !isGateBlocked else { return }
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        let targetWindow = NSApp.windows.first(where: { $0.identifier == Self.mainWindowIdentifier })
            ?? NSApp.windows.first(where: { $0.canBecomeKey && !$0.isFloatingPanel })
        targetWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func disconnectSession() {
        guard !isGateBlocked else { return }
        if let screenSharing, screenSharing.isConnectedOrConnecting {
            screenSharing.disconnect()
        }
        if let assistant, assistant.connected != nil {
            assistant.disconnect()
        }
        if let coordinator, coordinator.phase != .idle {
            Task { await coordinator.endSession() }
        }
    }
}
