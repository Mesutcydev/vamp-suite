import Foundation
import Network
import os

#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class BackgroundKeepaliveService: ObservableObject {
    enum State: String {
        case inactive
        case active
        case expired
        case unsupported

        var title: String {
            switch self {
            case .inactive: return "Inactive"
            case .active: return "Active"
            case .expired: return "Expired"
            case .unsupported: return "Unsupported"
            }
        }
    }

    @Published private(set) var state: State = .inactive

    /// Fired when a foreground/network/unlock event suggests the app should
    /// try to recover its session (e.g. reconnect). Always called on the main
    /// actor. Coalesced — caller is responsible for deduping rapid retries.
    var onWakeRequested: (() -> Void)?

    private let logger = Logger(subsystem: "com.mesutcy.remotedesktop.ios", category: "Keepalive")

    #if canImport(UIKit)
    /// Thread-safe holder so both the system expiration handler and `deinit` can end the
    /// background task synchronously without waiting for an async MainActor hop.
    private final class BackgroundTaskTokenBox: @unchecked Sendable {
        private let lock = NSLock()
        private var taskID: UIBackgroundTaskIdentifier = .invalid

        var isActive: Bool {
            lock.withLock { taskID != .invalid }
        }

        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.withLock { taskID = id }
        }

        func take() -> UIBackgroundTaskIdentifier {
            lock.withLock {
                let current = taskID
                taskID = .invalid
                return current
            }
        }
    }

    private let backgroundTaskBox = BackgroundTaskTokenBox()
    #endif

    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.mesutcy.remotedesktop.ios.keepalive.path")
    private var pathMonitorStarted = false
    /// Nil until the first path callback arrives so launch-time initialization never emits
    /// a spurious "network path satisfied" wake.
    private var lastPathStatus: NWPath.Status?
    /// Tracks active interface ordering/types so `.satisfied -> .satisfied` handoffs
    /// (e.g. Wi-Fi <-> Cellular or Tailscale tunnel up/down) trigger reconnect recovery.
    private var lastInterfaceSignature: String?
    private var notificationObservers: [NSObjectProtocol] = []

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        pathMonitor.cancel()
        #if canImport(UIKit)
        let pendingTaskID = backgroundTaskBox.take()
        if pendingTaskID != .invalid {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(pendingTaskID)
                }
            } else {
                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(pendingTaskID)
                }
            }
        }
        #endif
    }

    // MARK: - Lifecycle

    /// Install lifecycle/network observers. Call once at app launch.
    func installObservers() {
        installNotificationObservers()
        startPathMonitorIfNeeded()
    }

    /// Begin the short system background task used for cleanup/reconnect bookkeeping.
    /// Safe to call repeatedly.
    func begin() {
        #if canImport(UIKit)
        beginBackgroundTaskIfNeeded()
        state = backgroundTaskBox.isActive ? .active : .unsupported
        logger.info("Keepalive begin state=\(self.state.rawValue, privacy: .public)")
        #else
        state = .unsupported
        #endif
    }

    /// End the short system background task.
    func end() {
        endBackgroundTaskIfNeeded()
        if state != .expired { state = .inactive }
        logger.info("Keepalive end state=\(self.state.rawValue, privacy: .public)")
    }

    /// Trigger the wake callback unconditionally — used when we know the app
    /// just came back to the foreground.
    func requestWake(reason: String) {
        logger.info("Wake requested: \(reason, privacy: .public)")
        onWakeRequested?()
    }

    // MARK: - Background task

    #if canImport(UIKit)
    private func beginBackgroundTaskIfNeeded() {
        guard !backgroundTaskBox.isActive else { return }
        let box = backgroundTaskBox
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "RemoteDesktopKeepalive") { [weak self] in
            // End the background task promptly and synchronously inside UIKit's expiration
            // callback so iOS never terminates the app for an unended assertion.
            let expiredID = box.take()
            if expiredID != .invalid {
                UIApplication.shared.endBackgroundTask(expiredID)
            }
            Task { @MainActor [weak self] in
                self?.state = .expired
            }
        }
        box.set(taskID)
    }

    private func endBackgroundTaskIfNeeded() {
        let taskID = backgroundTaskBox.take()
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
        }
    }
    #else
    private func beginBackgroundTaskIfNeeded() {}
    private func endBackgroundTaskIfNeeded() {}
    #endif

    // MARK: - Wake observers

    private func installNotificationObservers() {
        guard notificationObservers.isEmpty else { return }
        let center = NotificationCenter.default

        #if canImport(UIKit)
        notificationObservers.append(
            center.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestWake(reason: "protectedDataDidBecomeAvailable")
                }
            }
        )

        notificationObservers.append(
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestWake(reason: "didBecomeActive")
                }
            }
        )

        #endif
    }

    private func startPathMonitorIfNeeded() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.handlePathUpdate(path)
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    private func handlePathUpdate(_ path: NWPath) {
        let newStatus = path.status
        let interfaceSignature = path.availableInterfaces
            .map { "\($0.name):\($0.type)" }
            .joined(separator: ",")

        guard let previousStatus = lastPathStatus else {
            // Seed baseline on the initial NWPath callback without firing a spurious wake.
            lastPathStatus = newStatus
            lastInterfaceSignature = interfaceSignature
            return
        }

        let previousSignature = lastInterfaceSignature
        lastPathStatus = newStatus
        lastInterfaceSignature = interfaceSignature

        if previousStatus != .satisfied && newStatus == .satisfied {
            requestWake(reason: "network path satisfied")
        } else if previousStatus == .satisfied && newStatus == .satisfied && previousSignature != interfaceSignature {
            requestWake(reason: "network interface handoff")
        }
    }
}
