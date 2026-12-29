#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import Network
import Security
import SharedProtocol
import TransportWebRTC
import os

/// The web control plane is private to this Mac and its Tailscale interface.
/// When Tailscale is available the listener accepts loopback (for `tailscale
/// serve`) and tailnet traffic, while rejecting ordinary LAN paths. Without
/// Tailscale it remains loopback-only.
struct HostBrowserControlStatus: Equatable, Sendable {
    let running: Bool
    let port: UInt16?
    let tailscaleHost: String?
    let pairingCode: String
    let pairingCodeExpiresAt: Date
    let lastError: String?

    var serveCommand: String? {
        guard let port else { return nil }
        return "tailscale serve --bg http://127.0.0.1:\(port)"
    }
}

/// Turns a Safari-control bind failure into an actionable host-dashboard line.
enum HostBrowserControlBindError {
    static func isAddressInUse(_ error: Error) -> Bool {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            return code == .EADDRINUSE
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EADDRINUSE) {
            return true
        }
        return error.localizedDescription.localizedCaseInsensitiveContains("Address already in use")
    }

    static func message(port: UInt16, error: Error, occupantName: String? = nil) -> String {
        guard isAddressInUse(error) else { return error.localizedDescription }
        let occupant = occupantName ?? listeningProcessName(on: port)
        if let occupant, !occupant.isEmpty {
            if occupant.localizedCaseInsensitiveContains("Vamp Terminal Host") {
                return "Port \(port) is already in use by Vamp Terminal Host. Quit that host, then tap Retry. Only one Mac host can run at a time."
            }
            if occupant.localizedCaseInsensitiveContains("Vamp Host") {
                return "Port \(port) is already in use by another Vamp Host. Quit the extra host, then tap Retry."
            }
            return "Port \(port) is already in use by \(occupant). Quit that app, then tap Retry so Safari control can start."
        }
        return "Port \(port) is already in use. Quit the other app using that port, then tap Retry."
    }

    static func parseLsofFieldOutput(_ text: String, excludingPID: pid_t) -> String? {
        var pid: pid_t?
        var name: String?
        var found: String?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let first = line.first else { continue }
            let value = String(line.dropFirst())
            switch first {
            case "p":
                if let currentPID = pid, currentPID != excludingPID, let name, !name.isEmpty {
                    found = name
                }
                pid = pid_t(value)
                name = nil
            case "c":
                name = value
            default:
                break
            }
        }
        if let currentPID = pid, currentPID != excludingPID, let name, !name.isEmpty {
            found = name
        }
        return found
    }

    static func listeningProcessName(on port: UInt16, excludingPID: pid_t = getpid()) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-Fpc", "-iTCP:\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(1)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return parseLsofFieldOutput(text, excludingPID: excludingPID)
    }
}

/// Normalizes the 12-digit code shown by the host. Pairing codes can be
/// pasted with spaces or hyphens, and whole-number digits from another locale
/// should behave the same as ASCII digits.
enum HostBrowserPairingCode {
    static let length = 12

    static func normalize(_ raw: String) -> String? {
        var digits = ""
        digits.reserveCapacity(length)

        for character in raw {
            let isFormatMark = character.unicodeScalars.allSatisfy {
                $0.properties.generalCategory == .format
            }
            if character.isWhitespace || character == "-" || character == "·" || isFormatMark {
                continue
            }
            guard let value = character.wholeNumberValue, (0...9).contains(value) else {
                return nil
            }
            digits.append(String(value))
        }

        return digits.count == length ? digits : nil
    }

    static func generate() -> String {
        // Draw from the CSPRNG explicitly rather than `Int.random(in:)` so the
        // pairing code's entropy source is auditable and guaranteed not to fall
        // back to a non-cryptographic generator on any platform. 12 decimal
        // digits are ~39.8 bits. Rejection sampling keeps the draw uniform:
        // 2^32 is not enough, so we draw 8 bytes and reduce modulo 10^12
        // only after discarding values above the largest multiple of 10^12
        // that fits in UInt64.
        let modulus: UInt64 = 1_000_000_000_000
        let unbiasedLimit = (UInt64.max / modulus) * modulus
        var value: UInt64 = 0
        repeat {
            let drawn = withUnsafeMutableBytes(of: &value) { buffer -> Bool in
                guard let base = buffer.baseAddress else { return false }
                return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base) == errSecSuccess
            }
            // Failing closed: a pairing code drawn from anything else would be guessable, and a
            // predictable code is worse than no host. This used to fall back to all-zero bytes.
            guard drawn else { fatalError("System randomness unavailable; refusing to issue a browser pairing code") }
        } while value >= unbiasedLimit
        return String(format: "%012llu", value % modulus)
    }

    static func isExpired(
        issuedAt: Date,
        at now: Date = Date(),
        lifetime: TimeInterval
    ) -> Bool {
        now.timeIntervalSince(issuedAt) >= lifetime
    }
}

/// Builds the private URL encoded in the host QR card. The pairing code is
/// never placed in the URL: the operator types it on a trusted screen, and
/// POST /api/pair exchanges it for a short-lived bearer token.
enum HostBrowserPairingLink {
    static func make(baseURL: String) -> String? {
        guard var components = URLComponents(string: baseURL),
              let scheme = components.scheme, !scheme.isEmpty,
              let host = components.host, !host.isEmpty else {
            return nil
        }

        if var queryItems = components.queryItems {
            queryItems.removeAll { $0.name == "pair" }
            components.queryItems = queryItems.isEmpty ? nil : queryItems
        }
        return components.url?.absoluteString
    }
}

/// A small, dependency-free browser gateway for terminal-only control.
///
/// The browser protocol is intentionally separate from the WebRTC media
/// session: Safari gets a focused task-chat terminal, not screen capture or
/// remote input. Each browser connection owns one bounded HostTerminalService
/// and therefore keeps up to eight shell tabs independent from one another.
final class HostBrowserControlService: @unchecked Sendable {
    static let defaultPort: UInt16 = 9475
    static let maxBrowserClients = 1
    static let pairingCodeLifetime: TimeInterval = 10 * 60
    static let browserTokenLifetime: TimeInterval = 30 * 60
    /// Wrong-code guesses a single remote IP may make within one window before
    /// being throttled. Per-IP (not global) so an attacker cannot lock out the
    /// legitimate user by burning a shared budget.
    static let maxPairFailuresPerWindow = 8
    static let pairFailureWindowSeconds: TimeInterval = 60
    /// Subprotocol name used to carry the bearer token during the WebSocket
    /// handshake, keeping the token out of the URL (which leaks to history,
    /// referrer headers, and logs). The client sends this name followed by the
    /// token; the server validates the token and echoes only the name back.
    static let webSocketAuthProtocol = "vamp-auth"
    static let maxHTTPBodyBytes = 4 * 1024
    static let maxWebSocketFrameBytes = 64 * 1024
    /// Maximum raw terminal bytes encoded into a single WebSocket output JSON event.
    /// 32 KB raw base64-encodes to ~43.7 KB, keeping the full JSON frame well under `maxWebSocketFrameBytes`.
    static let maxTerminalOutputChunkBytes = 32 * 1024
    /// Open connections that have not become the terminal WebSocket. Every request is short and
    /// answered with `Connection: close`, so anything still waiting after the timeout is idle.
    /// Without these two limits a handful of silent sockets can use up the host's file descriptors,
    /// which the signaling and data listeners share.
    static let maxConcurrentConnections = 32
    static let unupgradedConnectionTimeout: TimeInterval = 15
    /// A terminal socket with no input and no output for this long is closed. The pairing token
    /// lasts this long, but it was only checked at the upgrade, so an established socket (and its
    /// shells) outlived it forever. Activity keeps a session open, so a working user is never cut off.
    static let browserIdleTimeout: TimeInterval = 30 * 60
    private static let idleSweepInterval: TimeInterval = 60

    static func isIdle(lastActivity: Date, now: Date, timeout: TimeInterval = HostBrowserControlService.browserIdleTimeout) -> Bool {
        now.timeIntervalSince(lastActivity) > timeout
    }

    private let logger = Logger(subsystem: "com.remotedesktop.host", category: "BrowserControl")
    private let queue = DispatchQueue(label: "com.remotedesktop.host.browser-control", qos: .userInitiated)
    private var listener: NWListener?
    private var listenerReady = false
    private var lastError: String?
    private var bindAttempt = 0
    private var tailscaleListenerHost: String?
    private var clients: [UUID: BrowserClient] = [:]
    private var pairingCode = HostBrowserPairingCode.generate()
    private var pairingCodeIssuedAt = Date()
    /// Keeps the code shown in the host UI from becoming a permanently stale
    /// value after the ten-minute window. The work item runs on `queue`, the
    /// same serial queue that owns all pairing state.
    private var pairingCodeExpiryWorkItem: DispatchWorkItem?
    private var idleSweepTimer: DispatchSourceTimer?
    private var browserToken: String?
    private var browserTokenExpiresAt: Date?
    private struct PairFailureWindow {
        var count: Int
        var firstAt: Date
    }
    /// Pairing failures keyed by remote IP. Throttling per address (instead of
    /// globally) stops an attacker's guesses from consuming the legitimate
    /// user's attempt budget and locking them out.
    private var pairFailuresByAddress: [String: PairFailureWindow] = [:]

    /// These providers are installed by HostAppEnvironment after all of its
    /// dependencies have been initialized.
    var terminalModeProvider: () -> Bool = { false }
    var readClipboard: () -> String? = { nil }
    var writeClipboard: (String) -> Void = { _ in }
    var onStatusChange: (@Sendable (HostBrowserControlStatus) -> Void)?
    var workspaceService: HostWorkspaceService?
    /// Opens the trusted native Mac folder chooser. Browser JavaScript can
    /// request this action, but it can never choose or submit a host path.
    var requestWorkspaceAccess: ((@escaping @Sendable (Bool) -> Void) -> Void)?

    deinit {
        idleSweepTimer?.cancel()
        pairingCodeExpiryWorkItem?.cancel()
        listener?.cancel()
        for client in clients.values {
            client.connection.cancel()
        }
    }

    func start(port: UInt16 = HostBrowserControlService.defaultPort, tailscaleHost: String? = nil) {
        queue.async { [weak self] in
            // Resolve again on the service queue. The host environment may
            // start the browser service while the Tailscale daemon is still
            // waking up, and the direct tailnet endpoint should not depend on
            // a single early probe.
            let resolvedTailscaleHost = tailscaleHost ?? getTailscaleConnectionInfo()?.ipAddress
            self?.bindAttempt = 0
            self?._start(port: port, tailscaleHost: resolvedTailscaleHost)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?._stop()
        }
    }

    func stopSync() {
        queue.sync {
            _stop()
        }
    }

    func revokeSessionsForTerminalModeDisabled() {
        queue.async { [weak self] in
            guard let self else { return }
            self.revokeBrowserSessions(reason: "terminal-disabled")
            self.browserToken = nil
            self.browserTokenExpiresAt = nil
            self.publishStatus()
        }
    }

    @discardableResult
    func rotatePairingCode() -> HostBrowserControlStatus {
        queue.sync {
            issuePairingCode()
            revokeBrowserSessions(reason: "pairing-code-rotated")
            publishStatus()
            return currentStatusOnQueue()
        }
    }

    func currentStatus() -> HostBrowserControlStatus {
        queue.sync {
            if refreshExpiredPairingCodeIfNeeded() {
                publishStatus()
            }
            return currentStatusOnQueue()
        }
    }

    // MARK: Listener lifecycle

    private static let maxBindAttempts = 4

    private func _start(port: UInt16, tailscaleHost: String?) {
        let hasTailscaleHost = tailscaleHost.map { !$0.isEmpty } ?? false

        // Network.framework reserves a TCP port process-wide when a listener
        // is bound to loopback, so a second listener on the same port cannot
        // be added for the 100.x Tailscale address. Bind once to all local
        // interfaces when Tailscale is available; keep loopback-only mode
        // when no tailnet address is detected.
        if listener != nil,
           hasTailscaleHost,
           tailscaleListenerHost == nil {
            listener?.cancel()
            listener = nil
            listenerReady = false
        } else if listener != nil, listenerReady {
            publishStatus()
            return
        } else if listener != nil {
            listener?.cancel()
            listener = nil
            listenerReady = false
        }

        lastError = nil
        let bindHost = hasTailscaleHost ? NWEndpoint.Host("0.0.0.0") : .ipv4(.loopback)
        let label = hasTailscaleHost ? "loopback + Tailscale" : "loopback"
        do {
            let newListener = try makeListener(port: port, host: bindHost, label: label, tailscaleHost: tailscaleHost) { [weak self] stoppedListener in
                // A loopback listener can be replaced by the all-interface
                // listener once Tailscale wakes up. Its cancellation callback
                // may arrive after the replacement is installed, so it must
                // never clear a newer listener.
                guard let self, self.listener === stoppedListener else { return }
                self.listenerReady = false
                self.listener = nil
                self.tailscaleListenerHost = nil
            }
            listener = newListener
            listenerReady = false
            tailscaleListenerHost = hasTailscaleHost ? tailscaleHost : nil
            startIdleSweep()
            newListener.start(queue: queue)
            publishStatus()
        } catch {
            handleBindFailure(port: port, tailscaleHost: tailscaleHost, error: error)
        }
    }

    private func handleBindFailure(port: UInt16, tailscaleHost: String?, error: Error) {
        logger.error("Browser control listener failed: \(error.localizedDescription, privacy: .public)")
        guard listener == nil else { return }
        listenerReady = false
        tailscaleListenerHost = nil
        if HostBrowserControlBindError.isAddressInUse(error), bindAttempt + 1 < Self.maxBindAttempts {
            bindAttempt += 1
            let delay = pow(2.0, Double(bindAttempt - 1)) * 0.15
            logger.warning("Port \(port) is still busy; retrying Safari control bind (\(self.bindAttempt)/\(Self.maxBindAttempts - 1))")
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?._start(port: port, tailscaleHost: tailscaleHost)
            }
            return
        }
        publishStatus(error: HostBrowserControlBindError.message(port: port, error: error))
    }

    private func makeListener(
        port: UInt16,
        host: NWEndpoint.Host,
        label: String,
        tailscaleHost: String?,
        onStopped: @escaping @Sendable (NWListener) -> Void
    ) throws -> NWListener {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: host,
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        // The all-interface bind exists only so loopback and the Tailscale utun are both served.
        // Keep it off the LAN and cellular interfaces entirely; `allowsBrowserPath` still checks
        // every accepted connection.
        parameters.prohibitedInterfaceTypes = [.wifi, .wiredEthernet, .cellular]
        let newListener = try NWListener(using: parameters)
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.logger.info("Browser control \(label, privacy: .public) listener ready on port \(newListener?.port?.rawValue ?? 0)")
                self.bindAttempt = 0
                if let newListener, self.listener === newListener {
                    self.listenerReady = true
                    self.lastError = nil
                    // Issue the code only after the active listener is ready.
                    // A code shown while a replacement socket is still
                    // binding can otherwise look valid but hit the old host.
                    self.issuePairingCode()
                }
                self.publishStatus()
            case .failed(let error):
                let isCurrent = newListener.map { self.listener === $0 } ?? false
                if let newListener { onStopped(newListener) }
                guard isCurrent else { return }
                self.handleBindFailure(port: port, tailscaleHost: tailscaleHost, error: error)
            case .cancelled:
                if let newListener { onStopped(newListener) }
                self.publishStatus()
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        return newListener
    }

    private func startIdleSweep() {
        idleSweepTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.idleSweepInterval, repeating: Self.idleSweepInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            for client in self.clients.values where client.mode == .webSocket
                && Self.isIdle(lastActivity: client.lastActivityAt, now: now) {
                self.logger.info("Closing an idle browser terminal")
                self.remove(clientID: client.id, connection: client.connection)
            }
        }
        idleSweepTimer = timer
        timer.resume()
    }

    private func _stop() {
        idleSweepTimer?.cancel()
        idleSweepTimer = nil
        pairingCodeExpiryWorkItem?.cancel()
        pairingCodeExpiryWorkItem = nil
        lastError = nil
        bindAttempt = 0
        listener?.cancel()
        listener = nil
        listenerReady = false
        tailscaleListenerHost = nil
        revokeBrowserSessions(reason: "browser-server-stopped")
        browserToken = nil
        browserTokenExpiresAt = nil
        publishStatus()
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < Self.maxConcurrentConnections else {
            logger.warning("Rejecting browser connection: too many open connections")
            connection.cancel()
            return
        }
        let id = UUID()
        let client = BrowserClient(id: id, connection: connection)
        clients[id] = client
        queue.asyncAfter(deadline: .now() + Self.unupgradedConnectionTimeout) { [weak self] in
            guard let self, let pending = self.clients[id], pending.mode != .webSocket else { return }
            self.remove(clientID: id, connection: pending.connection)
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard self.allowsBrowserPath(
                    connection?.currentPath,
                    remoteEndpoint: connection?.endpoint
                ) else {
                    self.logger.warning("Rejecting browser connection outside loopback or Tailscale")
                    self.remove(clientID: id, connection: connection)
                    return
                }
                self.receive(on: client)
            case .failed, .cancelled:
                self.remove(clientID: id, connection: connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func allowsBrowserPath(_ path: NWPath?, remoteEndpoint: NWEndpoint?) -> Bool {
        guard tailscaleListenerHost != nil else { return true }
        guard let path else { return false }
        if path.usesInterfaceType(.loopback) { return true }
        // Never accept the LAN or cellular NIC even if a peer spoofs a CGNAT
        // source. Tailscale arrives as `.other` (utun).
        if path.usesInterfaceType(.wifi)
            || path.usesInterfaceType(.wiredEthernet)
            || path.usesInterfaceType(.cellular) {
            return false
        }
        // Network.framework labels Tailscale's utun as `.other`, but `.other`
        // also covers unrelated tunnels. Require the peer address itself to
        // be in Tailscale's documented CGNAT IPv4 block or ULA IPv6 prefix.
        guard path.usesInterfaceType(.other),
              case let .hostPort(host, _) = remoteEndpoint else { return false }
        return Self.isTailscaleAddress(host)
    }

    static func isTailscaleAddress(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 4 else { return false }
            // 100.64.0.0/10
            return bytes[0] == 100 && (64...127).contains(bytes[1])
        case .ipv6(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return false }
            // fd7a:115c:a1e0::/48
            return Array(bytes.prefix(6)) == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
        case .name(let name, _):
            // Connections accepted by a listener normally expose a numeric
            // endpoint. Keep names closed instead of trusting suffix text.
            return IPv4Address(name).map { isTailscaleAddress(.ipv4($0)) }
                ?? IPv6Address(name).map { isTailscaleAddress(.ipv6($0)) }
                ?? false
        @unknown default:
            return false
        }
    }

    private func remove(clientID: UUID, connection: NWConnection?) {
        guard let client = clients.removeValue(forKey: clientID) else { return }
        client.terminalService?.sessionDidEnd(reason: "browser-disconnected")
        client.agentSemanticService?.sessionDidEnd()
        if connection == nil || connection === client.connection {
            client.connection.cancel()
        }
    }

    // MARK: HTTP

    private func receive(on client: BrowserClient) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxWebSocketFrameBytes) { [weak self, weak client] data, _, isComplete, error in
            guard let self, let client else { return }
            if let error {
                self.logger.debug("Browser connection read ended: \(error.localizedDescription, privacy: .public)")
                self.remove(clientID: client.id, connection: client.connection)
                return
            }
            if let data, !data.isEmpty {
                client.receiveBuffer.append(data)
                if client.mode == .http {
                    self.handleHTTPBuffer(for: client)
                } else {
                    self.handleWebSocketBuffer(for: client)
                }
            }
            if isComplete {
                self.remove(clientID: client.id, connection: client.connection)
            } else if self.clients[client.id] != nil {
                // Re-arm on the next turn of the service queue. Re-entering
                // NWConnection.receive from inside its completion can leave a
                // manually upgraded TCP stream with no second read request;
                // that is especially visible when Safari/Chrome sends its
                // first WebSocket command after the 101 response.
                self.queue.async { [weak self, weak client] in
                    guard let self, let client, self.clients[client.id] != nil else { return }
                    self.receive(on: client)
                }
            }
        }
    }

    private func handleHTTPBuffer(for client: BrowserClient) {
        guard let headerEnd = client.receiveBuffer.range(of: Data("\r\n\r\n".utf8)) else {
            if client.receiveBuffer.count > 16 * 1024 {
                remove(clientID: client.id, connection: client.connection)
            }
            return
        }

        let headerData = client.receiveBuffer.subdata(in: 0..<headerEnd.lowerBound)
        let headerText = String(decoding: headerData, as: UTF8.self)
        let headerLines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = headerLines.first,
              let request = Self.parseRequestLine(requestLine) else {
            sendHTTP(.badRequest, body: "Bad request", to: client)
            return
        }

        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        // DNS rebinding: a web page can make its own name resolve to 127.0.0.1 and then pass the
        // same-origin check below. Only names this service is meant to be reached by are served.
        guard Self.isAllowedHostHeader(headers["host"]) else {
            logger.warning("Rejected browser request with an unexpected Host header")
            sendHTTP(.forbidden, body: "Host not allowed", to: client)
            return
        }

        let contentLength: Int
        if let rawContentLength = headers["content-length"] {
            guard let parsedContentLength = Int(rawContentLength),
                  parsedContentLength >= 0,
                  parsedContentLength <= Self.maxHTTPBodyBytes else {
                sendHTTP(.badRequest, body: "Invalid request body", to: client)
                return
            }
            contentLength = parsedContentLength
        } else {
            contentLength = 0
        }
        let bodyStart = headerEnd.upperBound
        guard client.receiveBuffer.count >= bodyStart + contentLength else { return }
        let body = client.receiveBuffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        client.receiveBuffer.removeSubrange(0..<(bodyStart + contentLength))

        if request.path == "/socket",
           request.method == "GET",
           headers["upgrade"]?.lowercased() == "websocket",
           let websocketKey = headers["sec-websocket-key"] {
            upgradeToWebSocket(client, request: request, headers: headers, key: websocketKey)
            return
        }

        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            // Scripts run only with this response's nonce, so markup injected into the page cannot
            // execute (there is no inline handler left either). Inline styles stay allowed.
            let nonce = Self.makeToken()
            let page = Self.nonced(BrowserControlWebAssets.indexHTML, nonce: nonce)
            sendHTTP(
                .ok,
                contentType: "text/html; charset=utf-8",
                body: page,
                contentSecurityPolicy: "default-src 'self'; style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'",
                to: client
            )
        case ("GET", "/api/status"):
            sendHTTP(.ok, contentType: "application/json", body: statusJSON(), to: client)
        case ("GET", let path) where path.hasPrefix("/assets/providers/"):
            sendProviderAsset(path: path, to: client)
        case ("POST", "/api/pair"):
            // Pairing creates a bearer credential. A hostile web page must not
            // be able to submit the visible 12-digit code through the user's
            // browser, so apply the same-origin rule used by the WebSocket
            // upgrade. Native/non-browser clients may omit Origin.
            guard Self.isAllowedBrowserOrigin(
                headers["origin"],
                hostHeader: headers["host"]
            ) else {
                logger.warning("Rejected browser pairing request with mismatched Origin")
                sendHTTP(.forbidden, body: "Origin not allowed", to: client)
                return
            }
            // Keep the QR handoff available even when a browser or proxy
            // drops the JSON body. The URL code is still validated against
            // the same one-time pairing secret below; this is not a second
            // authentication path.
            handlePair(body: body, client: client)
        default:
            sendHTTP(.notFound, body: "Not found", to: client)
        }
    }

    private func sendProviderAsset(path: String, to client: BrowserClient) {
        let name = String(path.dropFirst("/assets/providers/".count))
        let allowed: [String: String] = [
            "opencode.png": "image/png",
            "claude.jpg": "image/jpeg",
            "grok.jpg": "image/jpeg",
            "openai.jpg": "image/jpeg",
            "kimi.jpg": "image/jpeg",
        ]
        guard let contentType = allowed[name],
              let resourceURL = Bundle.main.resourceURL?.appendingPathComponent("BrowserProviders/").appendingPathComponent(name),
              let data = try? Data(contentsOf: resourceURL) else {
            sendHTTP(.notFound, body: "Not found", to: client)
            return
        }
        sendHTTP(.ok, contentType: contentType, data: data, to: client)
    }

    private func handlePair(body: Data, client: BrowserClient) {
        // The expiry work item normally rotates the code exactly at the
        // deadline. Refresh synchronously as well so a delayed serial-queue
        // callback can never leave the listener accepting stale state or
        // reporting an expired code as if it were still current.
        if refreshExpiredPairingCodeIfNeeded() {
            publishStatus()
        }
        guard terminalModeProvider() else {
            sendHTTP(.forbidden, contentType: "application/json", body: "{\"error\":\"terminal-disabled\"}", to: client)
            return
        }
        let remoteAddress = remoteAddress(of: client)
        guard canAttemptPairing(address: remoteAddress) else {
            sendHTTP(.tooManyRequests, body: "Too many pairing attempts", to: client)
            return
        }
        let payload = try? JSONDecoder().decode(BrowserPairRequest.self, from: body)
        let submittedCode = payload?.code.flatMap(HostBrowserPairingCode.normalize)
        guard let submittedCode,
              Self.constantTimeEqual(submittedCode, pairingCode),
              !HostBrowserPairingCode.isExpired(
                  issuedAt: pairingCodeIssuedAt,
                  lifetime: Self.pairingCodeLifetime
              ) else {
            logger.warning("Browser pairing rejected: invalid or expired code")
            recordPairFailure(address: remoteAddress)
            sendHTTP(.unauthorized, contentType: "application/json", body: "{\"error\":\"invalid-code\"}", to: client)
            return
        }

        // Pairing is an explicit handoff. If this browser, another tab, or a
        // phone already owns the single browser slot, retire that old socket
        // before issuing the new token. Previously the code was accepted and
        // returned 200, but the follow-up WebSocket then hit the capacity
        // guard and immediately closed, making QR/manual pairing appear to
        // have failed.
        revokeWebSocketSessions(reason: "browser-replaced")
        pairFailuresByAddress.removeValue(forKey: remoteAddress)
        // The code stays valid until it expires, so a second browser can pair while it is shown.
        // Rotating it on success breaks that handoff (HostTerminalServiceTests pins it).
        let token = Self.makeToken()
        browserToken = token
        browserTokenExpiresAt = Date().addingTimeInterval(Self.browserTokenLifetime)
        logger.info("Browser pairing accepted; issuing a fresh browser token")
        let response = BrowserPairResponse(token: token, expiresAt: browserTokenExpiresAt ?? Date())
        sendHTTP(.ok, contentType: "application/json", body: Self.jsonString(response), to: client)
    }

    private func canAttemptPairing(address: String) -> Bool {
        pruneExpiredPairFailures()
        guard let window = pairFailuresByAddress[address] else { return true }
        return window.count < Self.maxPairFailuresPerWindow
    }

    private func recordPairFailure(address: String) {
        pruneExpiredPairFailures()
        let now = Date()
        var window = pairFailuresByAddress[address] ?? PairFailureWindow(count: 0, firstAt: now)
        window.count += 1
        pairFailuresByAddress[address] = window

        // Once a single address exhausts its guess budget, rotate the code so
        // any partial progress from the brute-force attempt is invalidated.
        // This is deliberately aggressive: a full budget of wrong guesses from
        // one IP is an attack, not a typo.
        if window.count >= Self.maxPairFailuresPerWindow {
            logger.warning("Pairing guess budget exhausted from \(address); rotating pairing code")
            // Rotating the code must not clear the budget that just ran out (that made the
            // 429 unreachable), and must not end a browser that is already paired.
            issuePairingCode(resetFailureWindows: false, revokeSession: false)
            publishStatus()
        }
    }

    private func pruneExpiredPairFailures() {
        let now = Date()
        pairFailuresByAddress = pairFailuresByAddress.filter {
            now.timeIntervalSince($0.value.firstAt) < Self.pairFailureWindowSeconds
        }
    }

    private func remoteAddress(of client: BrowserClient) -> String {
        switch client.connection.endpoint {
        case .hostPort(let host, _):
            return "\(host)"
        default:
            return "unknown"
        }
    }

    private func statusJSON() -> String {
        if refreshExpiredPairingCodeIfNeeded() {
            publishStatus()
        }
        let status = currentStatusOnQueue()
        let response = BrowserStatusResponse(
            terminalModeEnabled: terminalModeProvider(),
            maxTerminals: HostTerminalService.maxActiveTerminals,
            running: status.running,
            pairingCodeExpiresAt: status.pairingCodeExpiresAt
        )
        return Self.jsonString(response)
    }

    private func upgradeToWebSocket(
        _ client: BrowserClient,
        request: BrowserHTTPRequest,
        headers: [String: String],
        key: String
    ) {
        // A browser WebSocket is authenticated with a bearer token, so a
        // cross-origin page must never be able to spend that token through the
        // user's browser. Non-browser WebSocket clients commonly omit Origin;
        // when it is present it must match this HTTP endpoint exactly.
        guard Self.isAllowedBrowserOrigin(
            headers["origin"],
            hostHeader: headers["host"]
        ) else {
            logger.warning("Rejected browser WebSocket with mismatched Origin")
            sendHTTP(.forbidden, body: "Origin not allowed", to: client)
            return
        }
        // The bearer token travels in the Sec-WebSocket-Protocol handshake
        // header instead of a `?token=` URL query: URLs leak into browser
        // history, referrer headers, and any intermediary logs, while
        // handshake headers do not. The client offers the fixed protocol name
        // followed by the token; we validate the token and echo the protocol
        // name back in the 101 response.
        let subprotocols = (headers["sec-websocket-protocol"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard subprotocols.first == Self.webSocketAuthProtocol,
              let token = subprotocols.dropFirst().first,
              let storedToken = browserToken,
              let expiresAt = browserTokenExpiresAt,
              Date() < expiresAt,
              Self.constantTimeEqual(token, storedToken) else {
            sendHTTP(.unauthorized, body: "Pair this browser first", to: client)
            return
        }
        guard terminalModeProvider() else {
            sendHTTP(.forbidden, contentType: "application/json", body: "{\"error\":\"terminal-disabled\"}", to: client)
            return
        }
        if clients.values.contains(where: { $0.mode == .webSocket }) {
            // Pairing is an explicit handoff. A tab can finish the HTTP
            // exchange and open its socket after an old tab is still present;
            // replacing the old socket here closes that race as well as the
            // earlier POST-side handoff.
            revokeWebSocketSessions(reason: "browser-replaced")
        }

        let accept = Self.websocketAcceptValue(key: key)
        // Echo the negotiated subprotocol back so the browser completes the
        // handshake; the token itself is never echoed.
        let response = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n"
            + "Sec-WebSocket-Protocol: \(Self.webSocketAuthProtocol)\r\n\r\n"

        // Switch the client into WebSocket mode before writing the 101
        // response. Chrome can send the first terminal-open frame as soon as
        // it observes the handshake, while NWConnection may still deliver
        // that frame through the receive callback that started in HTTP mode.
        // Deferring this state change until the send completion races the
        // browser and leaves tabs stuck at "Opening shell…" with no PTY.
        client.mode = .webSocket
        client.sessionID = UUID()
        let terminalService = HostTerminalService(workspaceService: workspaceService)
        terminalService.sendEnvelope = { [weak self, weak client] envelope in
            guard let self, let client else { return }
            self.queue.async {
                self.sendTerminalEnvelope(envelope, to: client)
            }
        }
        client.terminalService = terminalService
        let agentSemanticService = HostAgentSemanticService(workspaceService: workspaceService)
        agentSemanticService.sendEnvelope = { [weak self, weak client] envelope in
            guard let self, let client else { return }
            self.queue.async { self.sendTerminalEnvelope(envelope, to: client) }
        }
        client.agentSemanticService = agentSemanticService

        var browserCapabilities = [
            "terminal",
            "multiple-terminals",
            "clipboard",
            "approval-cards",
            "chat",
            "task-plans",
            "tmux",
            "screen"
        ]
        if workspaceService != nil {
            browserCapabilities.append("workspaces")
        }
        let hello = BrowserHelloEvent(
            sessionID: client.sessionID ?? UUID(),
            maxTerminals: HostTerminalService.maxActiveTerminals,
            features: BrowserFeatureCapabilities(chat: true, taskPlans: true, workspaces: workspaceService != nil),
            capabilities: browserCapabilities
        )
        sendRaw(Data(response.utf8), to: client) { [weak self, weak client] in
            guard let self, let client, self.clients[client.id] != nil else { return }
            self.sendJSON(hello, to: client)
            if let workspaceService = self.workspaceService {
                self.sendJSON(
                    BrowserWorkspaceEvent(
                        workspaces: [],
                        roots: workspaceService.availableBrowseRoots(),
                        error: nil
                    ),
                    to: client
                )
            }
            self.workspaceService?.listWorkspaces(refresh: false) { [weak self, weak client] workspaces, roots, error in
                guard let self, let client else { return }
                self.queue.async {
                    self.sendJSON(BrowserWorkspaceEvent(workspaces: workspaces, roots: roots, error: error), to: client)
                }
            }
        }

        // A client is allowed to pipeline its first frame with the upgrade
        // request. Process anything already buffered now that the protocol
        // mode has changed; otherwise it would sit until another frame arrives.
        if !client.receiveBuffer.isEmpty {
            handleWebSocketBuffer(for: client)
        }
    }

    /// Names the Safari terminal is reached by: IP literals (not rebindable), loopback and
    /// single-label names, MagicDNS (`*.ts.net`) and mDNS (`*.local`) names. Another domain is
    /// served only when listed in the `com.remotedesktop.host.browserAllowedHosts` default
    /// (exact name, or a leading-dot suffix such as `.example.test`).
    static func isAllowedHostHeader(_ hostHeader: String?, extraAllowed: [String]? = nil) -> Bool {
        guard let rawHost = hostHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else { return false }
        var name = rawHost.lowercased()
        if name.hasPrefix("[") {
            guard let close = name.firstIndex(of: "]") else { return false }
            return IPv6Address(String(name[name.index(after: name.startIndex)..<close])) != nil
        }
        if let colon = name.lastIndex(of: ":"), name.filter({ $0 == ":" }).count == 1 {
            name = String(name[..<colon])
        }
        if name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty else { return false }
        if IPv4Address(name) != nil || IPv6Address(name) != nil { return true }
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        if !name.contains(".") { return true }
        if name.hasSuffix(".ts.net") || name.hasSuffix(".local") { return true }
        let extra = extraAllowed
            ?? UserDefaults.standard.stringArray(forKey: "com.remotedesktop.host.browserAllowedHosts")
            ?? []
        return extra.map { $0.lowercased() }.contains { entry in
            entry.hasPrefix(".") ? name.hasSuffix(entry) : name == entry
        }
    }

    static func isAllowedBrowserOrigin(_ origin: String?, hostHeader: String?) -> Bool {
        guard let origin, !origin.isEmpty else { return true }
        guard origin != "null",
              let hostHeader,
              let components = URLComponents(string: origin),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased() else { return false }

        let originPort = components.port ?? (scheme == "https" ? 443 : 80)
        let expected = hostHeader.lowercased()
        let originAuthority = originPort == (scheme == "https" ? 443 : 80)
            ? host
            : "\(host):\(originPort)"
        return originAuthority == expected
    }

    @available(*, deprecated, renamed: "isAllowedBrowserOrigin(_:hostHeader:)")
    static func isAllowedWebSocketOrigin(_ origin: String?, hostHeader: String?) -> Bool {
        isAllowedBrowserOrigin(origin, hostHeader: hostHeader)
    }

    // MARK: WebSocket terminal protocol

    private func handleWebSocketBuffer(for client: BrowserClient) {
        while let frame = Self.decodeFrame(from: &client.receiveBuffer) {
            switch frame.opcode {
            case 0x8: // close
                sendWebSocketFrame(Data(), opcode: 0x8, to: client)
                remove(clientID: client.id, connection: client.connection)
                return
            case 0x9: // ping
                sendWebSocketFrame(frame.payload, opcode: 0xA, to: client)
            case 0x1: // text
                handleWebSocketCommand(frame.payload, client: client)
            default:
                sendError("unsupported-frame", to: client)
            }
        }
    }

    private func handleWebSocketCommand(_ data: Data, client: BrowserClient) {
        guard data.count <= Self.maxWebSocketFrameBytes,
              let command = try? JSONDecoder().decode(BrowserTerminalCommand.self, from: data),
              let type = command.type?.lowercased(),
              let sessionID = client.sessionID,
              let terminalService = client.terminalService else {
            sendError("invalid-command", to: client)
            return
        }
        guard terminalModeProvider() else {
            sendError("terminal-disabled", terminalID: command.terminalID, to: client)
            return
        }
        if type != "ping" { client.lastActivityAt = Date() }

        switch type {
        case "open":
            guard let terminalID = command.terminalID,
                  let cols = command.cols, let rows = command.rows,
                  cols > 0, rows > 0, cols <= 1000, rows <= 1000 else {
                sendError("invalid-terminal-size", terminalID: command.terminalID, to: client)
                return
            }
            if let startupCommand = command.startupCommand, startupCommand.utf8.count > TerminalOpenMessage.maxStartupCommandLength {
                sendError("startup-command-too-large", terminalID: command.terminalID, to: client)
                return
            }
            terminalService.handleOpen(TerminalOpenMessage(
                sessionID: sessionID,
                terminalID: terminalID,
                cols: cols,
                rows: rows,
                term: command.term ?? "xterm-256color",
                startupCommand: command.startupCommand,
                workspaceID: command.workspaceID,
                workingDirectory: command.workingDirectory
            ))
        case "input":
            guard let terminalID = command.terminalID,
                  let encoded = command.data,
                  let input = Data(base64Encoded: encoded),
                  !input.isEmpty,
                  input.count <= TerminalInputMessage.maxChunkBytes else {
                sendError("invalid-input", terminalID: command.terminalID, to: client)
                return
            }
            terminalService.handleInput(TerminalInputMessage(sessionID: sessionID, terminalID: terminalID, data: input))
        case "resize":
            guard let terminalID = command.terminalID,
                  let cols = command.cols, let rows = command.rows,
                  cols > 0, rows > 0, cols <= 1000, rows <= 1000 else {
                sendError("invalid-terminal-size", terminalID: command.terminalID, to: client)
                return
            }
            terminalService.handleResize(TerminalResizeMessage(sessionID: sessionID, terminalID: terminalID, cols: cols, rows: rows))
        case "close":
            guard let terminalID = command.terminalID else { sendError("invalid-terminal", to: client); return }
            terminalService.handleClose(TerminalCloseMessage(sessionID: sessionID, terminalID: terminalID, reason: "browser-requested"))
        case "agentprompt":
            guard let terminalID = command.terminalID,
                  let rawProvider = command.provider,
                  let provider = Self.browserProvider(rawProvider),
                  let prompt = command.prompt,
                  !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  prompt.utf8.count <= AgentPromptMessage.maxPromptBytes,
                  let service = client.agentSemanticService else {
                sendError("invalid-agent-prompt", terminalID: command.terminalID, to: client)
                return
            }
            service.handlePrompt(AgentPromptMessage(
                sessionID: sessionID,
                terminalID: terminalID,
                provider: provider,
                prompt: prompt,
                workingDirectory: command.workingDirectory
            ))
        case "clipboardget":
            let text = String((readClipboard() ?? "").prefix(ClipboardSyncMessage.maxContentLength))
            sendJSON(BrowserClipboardEvent(text: text), to: client)
        case "clipboardset":
            guard let text = command.text, text.utf8.count <= ClipboardSyncMessage.maxContentLength else {
                sendError("clipboard-too-large", terminalID: command.terminalID, to: client)
                return
            }
            writeClipboard(text)
            sendJSON(BrowserClipboardEvent(text: text), to: client)
        case "addworkspace":
            guard let requestWorkspaceAccess else {
                sendError("workspace-access-unavailable", to: client)
                return
            }
            requestWorkspaceAccess { [weak self, weak client] approved in
                guard let self, let client else { return }
                self.workspaceService?.listWorkspaces(refresh: true) { [weak self, weak client] workspaces, roots, error in
                    guard let self, let client else { return }
                    self.queue.async {
                        let message = approved ? error : (error ?? "Folder selection was cancelled on the Mac.")
                        self.sendJSON(BrowserWorkspaceEvent(workspaces: workspaces, roots: roots, error: message), to: client)
                    }
                }
            }
        case "ping":
            sendJSON(BrowserPongEvent(), to: client)
        default:
            sendError("unknown-command", terminalID: command.terminalID, to: client)
        }
    }

    private func sendTerminalEnvelope(_ envelope: DataChannelEnvelope, to client: BrowserClient) {
        client.lastActivityAt = Date()
        guard client.mode == .webSocket else {
            logger.warning("Dropping terminal envelope because browser client is not in WebSocket mode")
            return
        }
        switch envelope.kind {
        case .terminalReady:
            guard let message = try? envelope.decodeTerminalReady() else {
                logger.error("Could not decode terminal-ready envelope for browser")
                return
            }
            sendJSON(BrowserReadyEvent(terminalID: message.terminalID, cols: message.cols, rows: message.rows), to: client)
        case .terminalOutput:
            guard let message = try? envelope.decodeTerminalOutput() else {
                logger.error("Could not decode terminal-output envelope for browser")
                return
            }
            let chunkSize = Self.maxTerminalOutputChunkBytes
            if message.data.count <= chunkSize {
                sendJSON(BrowserOutputEvent(terminalID: message.terminalID, data: message.data.base64EncodedString(), sequence: message.sequence), to: client)
            } else {
                var offset = message.data.startIndex
                while offset < message.data.endIndex {
                    let end = message.data.index(offset, offsetBy: chunkSize, limitedBy: message.data.endIndex) ?? message.data.endIndex
                    let slice = message.data[offset..<end]
                    sendJSON(BrowserOutputEvent(terminalID: message.terminalID, data: Data(slice).base64EncodedString(), sequence: message.sequence), to: client)
                    offset = end
                }
            }
        case .terminalClose:
            guard let message = try? envelope.decodeTerminalClose() else {
                logger.error("Could not decode terminal-close envelope for browser")
                return
            }
            sendJSON(BrowserCloseEvent(terminalID: message.terminalID, reason: message.reason ?? "closed"), to: client)
        case .taskPlanEvent:
            guard let message = try? envelope.decodeTaskPlanEvent() else {
                logger.error("Could not decode task-plan event for browser")
                return
            }
            sendJSON(BrowserTaskPlanEvent(sessionID: message.sessionID, terminalID: message.terminalID, event: message.event), to: client)
        case .providerSemanticEvent:
            guard let message = try? envelope.decodeProviderSemanticEvent() else {
                logger.error("Could not decode provider semantic event for browser")
                return
            }
            sendJSON(BrowserProviderSemanticEvent(message: message), to: client)
        default:
            break
        }
    }

    private func sendError(_ code: String, terminalID: UUID? = nil, to client: BrowserClient) {
        sendJSON(BrowserErrorEvent(code: code, terminalID: terminalID), to: client)
    }

    private static func browserProvider(_ value: String) -> AgentProviderKind? {
        switch value.lowercased() {
        case "grok": return .grok
        case "opencode", "open-code": return .openCode
        case "claude": return .claude
        case "codex", "chatgpt": return .codex
        case "pi": return .pi
        case "commandcode", "command-code", "cmd": return .commandCode
        case "kimi": return .kimi
        case "qwen", "qwen-code": return .qwen
        case "aider": return .aider
        case "gemini", "gemini-cli": return .gemini
        default: return nil
        }
    }

    // MARK: Wire helpers

    static func nonced(_ html: String, nonce: String) -> String {
        html.replacingOccurrences(of: "<script>", with: "<script nonce=\"\(nonce)\">")
    }

    private func sendHTTP(
        _ status: HTTPStatus,
        contentType: String = "text/plain; charset=utf-8",
        body: String,
        contentSecurityPolicy: String = "default-src 'none'; frame-ancestors 'none'",
        to client: BrowserClient
    ) {
        let data = Data(body.utf8)
        let response = "HTTP/1.1 \(status.code) \(status.reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(data.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "Content-Security-Policy: \(contentSecurityPolicy)\r\n"
            + "Connection: close\r\n\r\n"
        sendRaw(Data(response.utf8) + data, to: client) { [weak self] in
            self?.remove(clientID: client.id, connection: client.connection)
        }
    }

    private func sendHTTP(
        _ status: HTTPStatus,
        contentType: String,
        data: Data,
        to client: BrowserClient
    ) {
        let response = "HTTP/1.1 \(status.code) \(status.reason)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(data.count)\r\n"
            + "Cache-Control: public, max-age=86400, immutable\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "Content-Security-Policy: default-src 'none'\r\n"
            + "Connection: close\r\n\r\n"
        sendRaw(Data(response.utf8) + data, to: client) { [weak self] in
            self?.remove(clientID: client.id, connection: client.connection)
        }
    }

    private func sendJSON<T: Encodable>(_ value: T, to client: BrowserClient) {
        guard let data = try? JSONEncoder().encode(value) else {
            logger.error("Could not encode browser WebSocket event")
            return
        }
        sendWebSocketFrame(data, opcode: 0x1, to: client)
    }

    private func sendRaw(_ data: Data, to client: BrowserClient, completion: (() -> Void)? = nil) {
        client.connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.queue.async { completion?() }
        })
    }

    private func sendWebSocketFrame(_ payload: Data, opcode: UInt8, to client: BrowserClient) {
        guard payload.count <= Self.maxWebSocketFrameBytes else {
            sendError("response-too-large", to: client)
            return
        }
        var frame = Data([0x80 | opcode])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= UInt16.max {
            frame.append(126)
            frame.append(contentsOf: UInt16(payload.count).bigEndianBytes)
        } else {
            frame.append(127)
            frame.append(contentsOf: UInt64(payload.count).bigEndianBytes)
        }
        frame.append(payload)
        sendRaw(frame, to: client)
    }

    private func publishStatus(error: String? = nil) {
        if let error {
            lastError = error
        } else if listenerReady {
            lastError = nil
        }
        onStatusChange?(currentStatusOnQueue())
    }

    private func currentStatusOnQueue() -> HostBrowserControlStatus {
        HostBrowserControlStatus(
            running: listener != nil && listenerReady,
            port: listener?.port?.rawValue,
            tailscaleHost: tailscaleListenerHost,
            pairingCode: pairingCode,
            pairingCodeExpiresAt: pairingCodeIssuedAt.addingTimeInterval(Self.pairingCodeLifetime),
            lastError: lastError
        )
    }

    private static func parseRequestLine(_ line: String) -> BrowserHTTPRequest? {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3, let url = URLComponents(string: parts[1]) else { return nil }
        var query: [String: String] = [:]
        for item in url.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        return BrowserHTTPRequest(method: parts[0].uppercased(), path: url.path.isEmpty ? "/" : url.path, query: query)
    }

    private static func websocketAcceptValue(key: String) -> String {
        let source = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        return Data(Insecure.SHA1.hash(data: source)).base64EncodedString()
    }

    private static func decodeFrame(from buffer: inout Data) -> BrowserWebSocketFrame? {
        guard buffer.count >= 2 else { return nil }
        let first = buffer[buffer.startIndex]
        let second = buffer[buffer.startIndex + 1]
        // Browser-to-server frames must be final, unfragmented, masked frames.
        // Rejecting anything else keeps this intentionally small parser from
        // accepting protocol variants it cannot safely reassemble.
        guard first & 0x80 != 0,
              first & 0x70 == 0,
              second & 0x80 != 0 else {
            buffer.removeAll()
            return BrowserWebSocketFrame(opcode: 0x8, payload: Data())
        }
        let opcode = first & 0x0F
        let masked = true
        var length = Int(second & 0x7F)
        var offset = 2
        if length == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            // readUInt16 already assembles the network-order bytes into a
            // host-order value. Applying a second endian swap makes every
            // launcher command over 125 bytes appear incomplete forever.
            length = Int(buffer.readUInt16(at: offset))
            offset += 2
        } else if length == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            let longLength = buffer.readUInt64(at: offset)
            guard longLength <= UInt64(Self.maxWebSocketFrameBytes) else {
                buffer.removeAll()
                return BrowserWebSocketFrame(opcode: 0x8, payload: Data())
            }
            length = Int(longLength)
            offset += 8
        }
        guard length <= Self.maxWebSocketFrameBytes,
              opcode != 0,
              opcode < 0x8 || length <= 125 else {
            buffer.removeAll()
            return BrowserWebSocketFrame(opcode: 0x8, payload: Data())
        }
        var mask: [UInt8] = []
        guard buffer.count >= offset + 4 else { return nil }
        mask = Array(buffer[offset..<(offset + 4)])
        offset += 4
        guard buffer.count >= offset + length else { return nil }
        var payload = Data(buffer[offset..<(offset + length)])
        buffer.removeSubrange(0..<(offset + length))
        if masked {
            for index in 0..<payload.count {
                payload[index] ^= mask[index % 4]
            }
        }
        return BrowserWebSocketFrame(opcode: opcode, payload: payload)
    }

    private func issuePairingCode(resetFailureWindows: Bool = true, revokeSession: Bool = true) {
        pairingCodeExpiryWorkItem?.cancel()
        pairingCode = HostBrowserPairingCode.generate()
        pairingCodeIssuedAt = Date()
        if revokeSession {
            browserToken = nil
            browserTokenExpiresAt = nil
        }
        if resetFailureWindows {
            pairFailuresByAddress.removeAll()
        }

        // Keep the host's displayed code and the listener's accepted code in
        // lockstep. Previously the code simply stayed on screen forever after
        // expiry, which made Safari show the misleading "invalid or expired"
        // error until the operator manually rotated it.
        let expiryWorkItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.listener != nil,
                  self.listenerReady,
                  HostBrowserPairingCode.isExpired(
                      issuedAt: self.pairingCodeIssuedAt,
                      lifetime: Self.pairingCodeLifetime
                  ) else {
                return
            }
            self.issuePairingCode(resetFailureWindows: true, revokeSession: false)
            self.publishStatus()
        }
        pairingCodeExpiryWorkItem = expiryWorkItem
        queue.asyncAfter(
            deadline: .now() + Self.pairingCodeLifetime,
            execute: expiryWorkItem
        )
    }

    /// Returns true when a live listener had an expired code and a fresh one
    /// was issued. Callers use the result to publish the new code to the host
    /// UI immediately, including when the expiry callback was delayed by other
    /// work on the serial queue.
    @discardableResult
    private func refreshExpiredPairingCodeIfNeeded() -> Bool {
        guard listener != nil,
              listenerReady,
              HostBrowserPairingCode.isExpired(
                  issuedAt: pairingCodeIssuedAt,
                  lifetime: Self.pairingCodeLifetime
              ) else {
            return false
        }
        issuePairingCode(resetFailureWindows: true, revokeSession: false)
        return true
    }

    private func revokeBrowserSessions(reason: String) {
        let currentClients = Array(clients.values)
        clients.removeAll()
        for client in currentClients {
            client.terminalService?.sessionDidEnd(reason: reason)
            client.agentSemanticService?.sessionDidEnd()
            client.connection.cancel()
        }
    }

    private func revokeWebSocketSessions(reason: String) {
        let websocketClients = clients.values.filter { $0.mode == .webSocket }
        for client in websocketClients {
            clients.removeValue(forKey: client.id)
            client.terminalService?.sessionDidEnd(reason: reason)
            client.agentSemanticService?.sessionDidEnd()
            client.connection.cancel()
        }
    }

    private static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // Effectively unreachable on Apple platforms; fall back to the
            // system CSPRNG rather than weakening the token.
            bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Data(lhs.utf8)
        let right = Data(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for (a, b) in zip(left, right) { difference |= a ^ b }
        return difference == 0
    }

    private static func jsonString<T: Encodable>(_ value: T) -> String {
        guard let data = try? JSONEncoder().encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class BrowserClient: @unchecked Sendable {
    enum Mode { case http, webSocket }

    let id: UUID
    let connection: NWConnection
    var mode: Mode = .http
    var receiveBuffer = Data()
    var sessionID: UUID?
    var terminalService: HostTerminalService?
    /// Last time the browser sent input or the shell produced output. A ping does not count.
    var lastActivityAt = Date()
    var agentSemanticService: HostAgentSemanticService?

    init(id: UUID, connection: NWConnection) {
        self.id = id
        self.connection = connection
    }
}

private struct BrowserHTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
}

private struct BrowserWebSocketFrame {
    let opcode: UInt8
    let payload: Data
}

private enum HTTPStatus {
    case ok, badRequest, unauthorized, forbidden, notFound, conflict, tooManyRequests

    var code: Int {
        switch self {
        case .ok: return 200
        case .badRequest: return 400
        case .unauthorized: return 401
        case .forbidden: return 403
        case .notFound: return 404
        case .conflict: return 409
        case .tooManyRequests: return 429
        }
    }

    var reason: String {
        switch self {
        case .ok: return "OK"
        case .badRequest: return "Bad Request"
        case .unauthorized: return "Unauthorized"
        case .forbidden: return "Forbidden"
        case .notFound: return "Not Found"
        case .conflict: return "Conflict"
        case .tooManyRequests: return "Too Many Requests"
        }
    }
}

private struct BrowserPairRequest: Decodable {
    let code: String?
}

private struct BrowserPairResponse: Encodable {
    let token: String
    let expiresAt: Date
}

private struct BrowserStatusResponse: Encodable {
    let terminalModeEnabled: Bool
    let maxTerminals: Int
    let running: Bool
    let pairingCodeExpiresAt: Date
}

private struct BrowserTerminalCommand: Decodable {
    let type: String?
    let terminalID: UUID?
    let cols: UInt16?
    let rows: UInt16?
    let term: String?
    let startupCommand: String?
    let workspaceID: UUID?
    let workingDirectory: String?
    let data: String?
    let text: String?
    let provider: String?
    let prompt: String?
}

private struct BrowserWorkspaceEvent: Encodable {
    let type = "workspaces"
    let workspaces: [RemoteWorkspace]
    let roots: [WorkspaceBrowseRoot]
    let error: String?
}

private struct BrowserHelloEvent: Encodable {
    let type = "hello"
    let sessionID: UUID
    let maxTerminals: Int
    let features: BrowserFeatureCapabilities
    let capabilities: [String]
}

private struct BrowserFeatureCapabilities: Encodable {
    let chat: Bool
    let taskPlans: Bool
    let workspaces: Bool
}

private struct BrowserReadyEvent: Encodable {
    let type = "ready"
    let terminalID: UUID
    let cols: UInt16
    let rows: UInt16
}

private struct BrowserOutputEvent: Encodable {
    let type = "output"
    let terminalID: UUID
    let data: String
    let sequence: UInt64
}

private struct BrowserCloseEvent: Encodable {
    let type = "close"
    let terminalID: UUID
    let reason: String
}

private struct BrowserTaskPlanEvent: Encodable {
    let type = "taskPlanEvent"
    let sessionID: UUID
    let terminalID: UUID
    let event: SessionTaskEvent
}

private struct BrowserProviderSemanticEvent: Encodable {
    let type = "providerSemanticEvent"
    let sessionID: UUID
    let terminalID: UUID
    let provider: AgentProviderKind
    let eventType: String
    let text: String?

    init(message: ProviderSemanticEventMessage) {
        sessionID = message.sessionID
        terminalID = message.terminalID
        provider = message.provider
        switch message.event {
        case .messageDelta(let value): eventType = "messageDelta"; text = value
        case .thinkingDelta(let value): eventType = "thinkingDelta"; text = value
        case .permissionRequested(let value): eventType = "permissionRequested"; text = value
        case .sessionIdentifier(let value): eventType = "sessionIdentifier"; text = value
        case .completed: eventType = "completed"; text = nil
        case .failed(let value): eventType = "failed"; text = value
        case .taskPlan: eventType = "taskPlan"; text = nil
        case .diff(let summary):
            eventType = "diff"
            text = summary.path.map { "\($0)\n\(summary.unifiedDiff)" } ?? summary.unifiedDiff
        }
    }
}

private struct BrowserErrorEvent: Encodable {
    let type = "error"
    let code: String
    let terminalID: UUID?
}

private struct BrowserClipboardEvent: Encodable {
    let type = "clipboard"
    let text: String
}

private struct BrowserPongEvent: Encodable {
    let type = "pong"
}

private extension UInt16 {
    var bigEndianBytes: [UInt8] { [UInt8(self >> 8), UInt8(self & 0xFF)] }
}

private extension UInt64 {
    var bigEndianBytes: [UInt8] {
        [
            UInt8((self >> 56) & 0xFF), UInt8((self >> 48) & 0xFF),
            UInt8((self >> 40) & 0xFF), UInt8((self >> 32) & 0xFF),
            UInt8((self >> 24) & 0xFF), UInt8((self >> 16) & 0xFF),
            UInt8((self >> 8) & 0xFF), UInt8(self & 0xFF)
        ]
    }
}

private extension Data {
    func readUInt16(at offset: Int) -> UInt16 {
        let a = UInt16(self[self.startIndex + offset])
        let b = UInt16(self[self.startIndex + offset + 1])
        return (a << 8) | b
    }

    func readUInt64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(self[self.startIndex + offset + index])
        }
        return value
    }
}

enum BrowserControlWebAssets {
    static let indexHTML: String = loadIndexHTML()

    private static func loadIndexHTML() -> String {
        if let bundleURL = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "BrowserControl"),
           let html = try? String(contentsOf: bundleURL, encoding: .utf8),
           !html.isEmpty {
            return html
        }
        // Fallback for `swift test` and unbundled development runs before Package.swift
        // declares the BrowserControl folder resource.
        let sourceFallbackURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("BrowserControl")
            .appendingPathComponent("index.html")
        if let html = try? String(contentsOf: sourceFallbackURL, encoding: .utf8),
           !html.isEmpty {
            return html
        }
        return """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8"><title>Vamp Terminal</title></head>
        <body><p>Vamp Terminal web interface resource could not be loaded. Reinstall or rebuild the host app.</p></body></html>
        """
    }
}
#endif
