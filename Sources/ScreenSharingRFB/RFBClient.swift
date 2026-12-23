import CoreGraphics
import Darwin
import Foundation
import Network
import SharedModels
import SharedUtilities
import os

private let rfbLog = Logger(subsystem: "com.mesutcy.remotedesktop", category: "ScreenSharingRFB")

/// Enforces that direct (non-SSH-tunneled) Screen Sharing / RFB connections never send
/// unencrypted screen frames or keystrokes over the public internet.
public enum RFBNetworkSecurityPolicy {
    public struct PublicNetworkBlocked: LocalizedError, Equatable, Sendable {
        public let host: String
        public var errorDescription: String? {
            "Direct Screen Sharing to “\(host)” was blocked because it appears to be a public address. Connect over local Wi-Fi, your private Tailscale network, or enable SSH Tunnel."
        }
        public init(host: String) { self.host = host }
    }

    /// Returns `true` for RFC 1918 LAN, link-local, loopback, Tailscale CGNAT/ULA, `.local`, and `.ts.net` hosts.
    public static func isPrivateOrLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        guard !host.isEmpty else { return false }

        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".local.") || host.hasSuffix(".ts.net") || host.hasSuffix(".lan") || host.hasSuffix(".home") || host.hasSuffix(".internal") {
            return true
        }
        // Single-label LAN hostnames (no dots, no colons, e.g. "studio-mac") resolve on local search domain.
        if !host.contains(".") && !host.contains(":") {
            return true
        }

        // Numeric IPv4 check
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4) { Array($0) }
            return isPrivateIPv4(bytes)
        }

        // Numeric IPv6 check (strip optional %zone)
        let v6Base = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, v6Base, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            return isPrivateIPv6(bytes)
        }

        return false
    }

    /// Resolves hostnames once and confirms at least one private / Tailscale / loopback address
    /// so public-internet DNS names cannot bypass the direct-RFB guard.
    public static func validateDirectRFBHost(_ rawHost: String) async throws {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if isPrivateOrLoopbackHost(trimmed) { return }

        let allowed = await Task.detached(priority: .utility) { () -> Bool in
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var resolved: UnsafeMutablePointer<addrinfo>?
            let candidate = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard getaddrinfo(candidate, nil, &hints, &resolved) == 0, let resolved else {
                return false
            }
            defer { freeaddrinfo(resolved) }
            var ptr: UnsafeMutablePointer<addrinfo>? = resolved
            var sawAny = false
            while let entry = ptr {
                defer { ptr = entry.pointee.ai_next }
                guard let sa = entry.pointee.ai_addr else { continue }
                sawAny = true
                switch Int32(sa.pointee.sa_family) {
                case AF_INET:
                    var addr = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    let bytes = withUnsafeBytes(of: &addr) { Array($0) }
                    if !isPrivateIPv4(bytes) { return false }
                case AF_INET6:
                    var addr = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                    let bytes = withUnsafeBytes(of: &addr) { Array($0) }
                    if !isPrivateIPv6(bytes) { return false }
                default:
                    return false
                }
            }
            return sawAny
        }.value

        if !allowed {
            throw PublicNetworkBlocked(host: trimmed)
        }
    }

    public static func isPrivateIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        if b[0] == 127 { return true }                              // 127.0.0.0/8 loopback
        if b[0] == 10 { return true }                               // 10.0.0.0/8 RFC 1918
        if b[0] == 172 && (16...31).contains(b[1]) { return true }  // 172.16.0.0/12 RFC 1918
        if b[0] == 192 && b[1] == 168 { return true }               // 192.168.0.0/16 RFC 1918
        if b[0] == 169 && b[1] == 254 { return true }               // 169.254.0.0/16 link-local
        if b[0] == 100 && (64...127).contains(b[1]) { return true } // 100.64.0.0/10 Tailscale CGNAT
        return false
    }

    public static func isPrivateIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return false }
        if b.dropLast().allSatisfy({ $0 == 0 }) && b[15] == 1 { return true } // ::1 loopback
        if (b[0] & 0xFE) == 0xFC { return true }                              // fc00::/7 ULA (includes Tailscale fd7a:...)
        if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return true }              // fe80::/10 link-local
        return false
    }
}

public enum RFBQualityMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Balanced adaptive update cadence (~30-60 Hz) with ZRLE compression.
    case balanced
    /// Uncapped update cadence for sharpest responsiveness on fast Wi-Fi.
    case sharp
    /// Throttled update cadence (~15 Hz) for slower cellular / Tailscale links.
    case lowBandwidth

    public var id: String { rawValue }

    var minUpdateIntervalNanoseconds: UInt64 {
        switch self {
        case .sharp: return 0
        case .balanced: return 16_000_000      // ~60 Hz cap
        case .lowBandwidth: return 66_000_000  // ~15 Hz cap
        }
    }
}

public enum RFBClientState: Equatable, Sendable {
    case disconnected
    case connecting
    case authenticating
    case connected(desktopName: String, width: Int, height: Int)
    case failed(String)
}

public struct RFBClientStats: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var fps: Double
    public var kbps: Double
    public var framesReceived: Int

    public init(width: Int = 0, height: Int = 0, fps: Double = 0, kbps: Double = 0, framesReceived: Int = 0) {
        self.width = width
        self.height = height
        self.fps = fps
        self.kbps = kbps
        self.framesReceived = framesReceived
    }
}

public enum RFBClientError: LocalizedError, Sendable {
    case invalidEndpoint(String)
    case connectionClosed
    case invalidHandshake(String)
    case unsupportedProtocolVersion(String)
    case connectionTimeout
    case networkFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let value):
            return "Invalid Mac address or port: \(value)."
        case .connectionClosed:
            return "The Screen Sharing connection was closed by the Mac."
        case .invalidHandshake(let detail):
            return "Unexpected Screen Sharing handshake: \(detail)."
        case .unsupportedProtocolVersion(let version):
            return "Unsupported Screen Sharing version (\(version))."
        case .connectionTimeout:
            return "Timed out connecting to Screen Sharing. Make sure Screen Sharing is turned on in System Settings → General → Sharing."
        case .networkFailure(let detail):
            return "Could not reach Screen Sharing: \(detail)"
        }
    }
}

/// Async buffered byte stream over an `NWConnection`.
private final class RFBConnectionStream: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.mesutcy.remotedesktop.rfb.io", qos: .userInteractive)
    private var buffer = Data()
    private var bufferCursor = 0
    private var isClosed = false

    private static func readableNetworkError(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return "Connection refused on Screen Sharing port (5900). Make sure Screen Sharing is turned on in macOS System Settings → General → Sharing."
            case .EHOSTUNREACH, .ENETUNREACH:
                return "No route to this Mac. Check that both devices are on the same Wi-Fi (or Tailscale is connected) and Local Network access is enabled."
            case .ETIMEDOUT:
                return "Connection timed out. Make sure your Mac is awake and reachable on your network."
            case .ECONNRESET:
                return "The Screen Sharing connection was reset by the Mac."
            default:
                return error.localizedDescription
            }
        case .dns:
            return "Could not resolve the Mac’s hostname. Try its IP address or check Wi-Fi / Tailscale."
        default:
            return error.localizedDescription
        }
    }

    init(host: String, port: UInt16) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw RFBClientError.invalidEndpoint("\(host):\(port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.connectionTimeout = 12
        let params = NWParameters(tls: nil, tcp: tcp)
        self.connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
    }

    func connect(timeoutSeconds: Double = 12) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class ConnectGate: @unchecked Sendable {
                private let lock = NSLock()
                private var finished = false
                private let continuation: CheckedContinuation<Void, Error>
                init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
                func finish(_ result: Result<Void, Error>) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !finished else { return }
                    finished = true
                    continuation.resume(with: result)
                }
            }
            let gate = ConnectGate(continuation)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.finish(.success(()))
                case .failed(let error):
                    gate.finish(.failure(RFBClientError.networkFailure(Self.readableNetworkError(error))))
                case .cancelled:
                    gate.finish(.failure(RFBClientError.connectionClosed))
                case .waiting(let error):
                    // Surface immediate local-network refusals quickly rather than hanging forever.
                    if case .posix(let code) = error, code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                        gate.finish(.failure(RFBClientError.networkFailure(Self.readableNetworkError(error))))
                    }
                default:
                    break
                }
            }

            connection.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeoutSeconds) {
                gate.finish(.failure(RFBClientError.connectionTimeout))
            }
        }
        // Clear startup handler once connected so mid-session cancellations surface through reads.
        connection.stateUpdateHandler = nil
    }

    func close() {
        queue.async { [weak self] in
            guard let self, !self.isClosed else { return }
            self.isClosed = true
            self.connection.cancel()
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: RFBClientError.networkFailure(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    /// Fire-and-forget send for high-frequency pointer/key input without awaiting round-trip.
    func sendFireAndForget(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func readExact(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while buffer.count - bufferCursor < count {
            // Compact consumed prefix periodically so buffer memory stays bounded.
            if bufferCursor > 65_536 {
                buffer = Data(buffer[bufferCursor...])
                bufferCursor = 0
            }
            let chunk = try await receiveChunk()
            guard !chunk.isEmpty else {
                throw RFBClientError.connectionClosed
            }
            buffer.append(chunk)
        }
        let slice = Data(buffer[bufferCursor..<(bufferCursor + count)])
        bufferCursor += count
        if bufferCursor == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferCursor = 0
        }
        return slice
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: RFBClientError.networkFailure(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: RFBClientError.connectionClosed)
                } else {
                    continuation.resume(throwing: RFBClientError.connectionClosed)
                }
            }
        }
    }
}

/// Complete RFB 3.8 + macOS Screen Sharing (ARD Type 30) client.
///
/// Connects directly to macOS built-in Screen Sharing (`screensharingd`) or any standard
/// VNC server over LAN, Tailscale, or an SSH tunnel — with no Mac companion app needed.
@MainActor
public final class RFBClientSession: ObservableObject {
    @Published public private(set) var state: RFBClientState = .disconnected
    @Published public private(set) var desktopName: String = ""
    @Published public private(set) var desktopSize: CGSize = .zero
    @Published public private(set) var screens: [RFBScreen] = []
    @Published public private(set) var selectedScreenID: UInt32? = nil
    @Published public private(set) var latestFrame: CGImage?
    @Published public private(set) var cursorImage: CGImage?
    @Published public private(set) var cursorHotspot: CGPoint = .zero
    @Published public private(set) var pointerPosition: CGPoint = .zero
    @Published public private(set) var stats = RFBClientStats()
    @Published public var qualityMode: RFBQualityMode = .balanced
    @Published public var isViewOnly: Bool = false {
        didSet {
            if isViewOnly && currentButtonMask != 0, let stream {
                currentButtonMask = 0
                let msg = RFBWireMessage.pointerEvent(
                    x: UInt16(clamping: lastPointerX),
                    y: UInt16(clamping: lastPointerY),
                    buttonMask: 0
                )
                stream.sendFireAndForget(msg)
            }
        }
    }

    /// Invoked whenever the Mac sends clipboard text (`ServerCutText`).
    public var onRemoteClipboard: ((String) -> Void)?
    /// Invoked when the remote Mac rings the system bell (`Bell` message).
    public var onBell: (() -> Void)?

    private var stream: RFBConnectionStream?
    private var runTask: Task<Void, Never>?
    private var currentButtonMask: UInt8 = 0
    private var lastPointerX: Int = 0
    private var lastPointerY: Int = 0
    private var pointerResidualX: Double = 0
    private var pointerResidualY: Double = 0
    private var scrollResidualX: Double = 0
    private var scrollResidualY: Double = 0
    private var activeCropRect: CGRect?
    private var activeFramebuffer: RFBFramebuffer?

    public init() {}

    deinit {
        runTask?.cancel()
        stream?.close()
    }

    /// Selects a specific Mac display (from `screens`) or `nil` for all displays combined.
    public func selectScreen(_ screenID: UInt32?) {
        selectedScreenID = screenID
        if let screenID, let screen = screens.first(where: { $0.id == screenID }) {
            activeCropRect = CGRect(x: screen.x, y: screen.y, width: screen.width, height: screen.height)
        } else {
            activeCropRect = nil
        }
        clampOrCenterPointerInVisibleRect()
        if let activeFramebuffer {
            latestFrame = activeFramebuffer.makeCGImage(cropRect: activeCropRect)
        }
        requestFullRefresh()
    }

    private func clampOrCenterPointerInVisibleRect() {
        let rect = visibleDesktopRect
        guard rect.width > 0, rect.height > 0 else { return }
        if lastPointerX < Int(rect.minX) || lastPointerX >= Int(rect.maxX)
            || lastPointerY < Int(rect.minY) || lastPointerY >= Int(rect.maxY) {
            lastPointerX = Int(rect.midX)
            lastPointerY = Int(rect.midY)
            pointerPosition = CGPoint(x: lastPointerX, y: lastPointerY)
        }
    }

    func applyDesktopLayoutForTesting(size: CGSize, screens: [RFBScreen]) {
        self.desktopSize = size
        self.screens = screens
    }

    /// The coordinate rect of the currently displayed desktop (full framebuffer or selected display).
    public var visibleDesktopRect: CGRect {
        if let activeCropRect {
            return activeCropRect
        }
        return CGRect(origin: .zero, size: desktopSize)
    }

    public func connect(
        host: String,
        port: UInt16 = 5900,
        credentials: RFBCredentials,
        viewOnly: Bool = false
    ) {
        disconnect()
        self.isViewOnly = viewOnly
        self.state = .connecting
        self.desktopName = ""
        self.desktopSize = .zero
        self.screens = []
        self.selectedScreenID = nil
        self.activeCropRect = nil
        self.activeFramebuffer = nil
        self.latestFrame = nil
        self.cursorImage = nil
        self.cursorHotspot = .zero
        self.pointerPosition = .zero
        self.stats = RFBClientStats()

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0 else {
            state = .failed(RFBClientError.invalidEndpoint("\(host):\(port)").localizedDescription)
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSession(host: trimmedHost, port: port, credentials: credentials)
        }
        self.runTask = task
    }

    public func disconnect() {
        runTask?.cancel()
        runTask = nil
        stream?.close()
        stream = nil
        activeFramebuffer = nil
        currentButtonMask = 0
        heldMacKeys = RFBHeldKeys()
        if state != .disconnected {
            state = .disconnected
        }
    }

    /// Requests a full non-incremental framebuffer refresh (e.g., after display change or foreground resume).
    public func requestFullRefresh() {
        guard let stream, desktopSize.width > 0, desktopSize.height > 0 else { return }
        let rect = visibleDesktopRect
        guard rect.size.width > 0, rect.size.height > 0 else { return }
        let msg = RFBWireMessage.framebufferUpdateRequest(
            incremental: false,
            x: UInt16(clamping: max(0, Int(rect.origin.x))),
            y: UInt16(clamping: max(0, Int(rect.origin.y))),
            width: UInt16(clamping: max(0, Int(rect.size.width))),
            height: UInt16(clamping: max(0, Int(rect.size.height)))
        )
        stream.sendFireAndForget(msg)
    }

    // MARK: - Pointer & Keyboard Input

    /// Maps normalized `[0, 1]` coordinates within the currently visible display to absolute RFB coordinates.
    public func sendPointerNormalized(x: Double, y: Double, buttonMask: UInt8? = nil) {
        guard !isViewOnly, let stream, desktopSize.width > 0, desktopSize.height > 0 else { return }
        let rect = visibleDesktopRect
        let clampedX = min(max(x, 0), 1)
        let clampedY = min(max(y, 0), 1)
        let absX = Int((rect.origin.x + clampedX * rect.size.width).rounded())
        let absY = Int((rect.origin.y + clampedY * rect.size.height).rounded())
        let clampedAbsX = min(max(absX, 0), max(Int(desktopSize.width) - 1, 0))
        let clampedAbsY = min(max(absY, 0), max(Int(desktopSize.height) - 1, 0))
        lastPointerX = clampedAbsX
        lastPointerY = clampedAbsY
        pointerResidualX = 0
        pointerResidualY = 0
        pointerPosition = CGPoint(x: clampedAbsX, y: clampedAbsY)
        let mask = buttonMask ?? currentButtonMask
        currentButtonMask = mask
        let msg = RFBWireMessage.pointerEvent(
            x: UInt16(clamping: clampedAbsX),
            y: UInt16(clamping: clampedAbsY),
            buttonMask: mask
        )
        stream.sendFireAndForget(msg)
    }

    /// Moves the pointer by a relative pixel delta (for trackpad mode and mouse movement).
    /// Accumulates sub-pixel remainders so slow / 120Hz ProMotion trackpad glides never drop to zero.
    public func sendPointerDelta(dx: Double, dy: Double) {
        guard !isViewOnly, let stream, desktopSize.width > 0, desktopSize.height > 0 else { return }
        let rect = visibleDesktopRect
        let minX = Int(rect.minX)
        let maxX = max(minX, Int(rect.maxX) - 1)
        let minY = Int(rect.minY)
        let maxY = max(minY, Int(rect.maxY) - 1)

        if (dx > 0 && pointerResidualX < 0) || (dx < 0 && pointerResidualX > 0) {
            pointerResidualX = 0
        }
        if (dy > 0 && pointerResidualY < 0) || (dy < 0 && pointerResidualY > 0) {
            pointerResidualY = 0
        }
        pointerResidualX += dx
        pointerResidualY += dy
        let stepX = Int(pointerResidualX.rounded(.towardZero))
        let stepY = Int(pointerResidualY.rounded(.towardZero))
        pointerResidualX -= Double(stepX)
        pointerResidualY -= Double(stepY)
        guard stepX != 0 || stepY != 0 else { return }

        let nextX = min(max(lastPointerX + stepX, minX), maxX)
        let nextY = min(max(lastPointerY + stepY, minY), maxY)
        if nextX == minX || nextX == maxX { pointerResidualX = 0 }
        if nextY == minY || nextY == maxY { pointerResidualY = 0 }
        guard nextX != lastPointerX || nextY != lastPointerY else { return }

        lastPointerX = nextX
        lastPointerY = nextY
        pointerPosition = CGPoint(x: nextX, y: nextY)
        let msg = RFBWireMessage.pointerEvent(
            x: UInt16(clamping: nextX),
            y: UInt16(clamping: nextY),
            buttonMask: currentButtonMask
        )
        stream.sendFireAndForget(msg)
    }

    public func setPointerButton(_ maskBit: UInt8, down: Bool) {
        // Always allow releasing held buttons even if View Only flipped on mid-drag.
        guard (!isViewOnly || !down), let stream else { return }
        if down {
            currentButtonMask |= maskBit
        } else {
            currentButtonMask &= ~maskBit
        }
        let msg = RFBWireMessage.pointerEvent(
            x: UInt16(clamping: lastPointerX),
            y: UInt16(clamping: lastPointerY),
            buttonMask: currentButtonMask
        )
        stream.sendFireAndForget(msg)
    }

    public func sendClickAtCurrentPosition(buttonMask: UInt8) {
        guard !isViewOnly, let stream else { return }
        let downMask = currentButtonMask | buttonMask
        let upMask = currentButtonMask & ~buttonMask
        var batch = RFBWireMessage.pointerEvent(
            x: UInt16(clamping: lastPointerX),
            y: UInt16(clamping: lastPointerY),
            buttonMask: downMask
        )
        batch.append(RFBWireMessage.pointerEvent(
            x: UInt16(clamping: lastPointerX),
            y: UInt16(clamping: lastPointerY),
            buttonMask: upMask
        ))
        currentButtonMask = upMask
        stream.sendFireAndForget(batch)
    }

    public func sendClickNormalized(x: Double, y: Double, buttonMask: UInt8) {
        sendPointerNormalized(x: x, y: y, buttonMask: currentButtonMask)
        sendClickAtCurrentPosition(buttonMask: buttonMask)
    }

    public func sendScroll(deltaX: Double, deltaY: Double) {
        guard !isViewOnly, let stream else { return }
        var batch = Data()
        let x = UInt16(clamping: lastPointerX)
        let y = UInt16(clamping: lastPointerY)

        // Accumulate fractional deltas so slow / 120Hz ProMotion trackpad gestures never round away to 0.
        if (deltaY > 0 && scrollResidualY < 0) || (deltaY < 0 && scrollResidualY > 0) {
            scrollResidualY = 0
        }
        scrollResidualY += deltaY
        let vRaw = Int(scrollResidualY.rounded(.towardZero))
        if vRaw != 0 {
            scrollResidualY -= Double(vRaw)
            let vSteps = min(abs(vRaw), 6)
            let bit = vRaw > 0 ? RFBMouseButtonMask.scrollUp : RFBMouseButtonMask.scrollDown
            for _ in 0..<vSteps {
                batch.append(RFBWireMessage.pointerEvent(x: x, y: y, buttonMask: currentButtonMask | bit))
                batch.append(RFBWireMessage.pointerEvent(x: x, y: y, buttonMask: currentButtonMask))
            }
        }

        if (deltaX > 0 && scrollResidualX < 0) || (deltaX < 0 && scrollResidualX > 0) {
            scrollResidualX = 0
        }
        scrollResidualX += deltaX
        let hRaw = Int(scrollResidualX.rounded(.towardZero))
        if hRaw != 0 {
            scrollResidualX -= Double(hRaw)
            let hSteps = min(abs(hRaw), 6)
            let bit = hRaw > 0 ? RFBMouseButtonMask.scrollLeft : RFBMouseButtonMask.scrollRight
            for _ in 0..<hSteps {
                batch.append(RFBWireMessage.pointerEvent(x: x, y: y, buttonMask: currentButtonMask | bit))
                batch.append(RFBWireMessage.pointerEvent(x: x, y: y, buttonMask: currentButtonMask))
            }
        }

        if !batch.isEmpty {
            stream.sendFireAndForget(batch)
        }
    }

    public func sendKeySym(_ keysym: UInt32, down: Bool) {
        guard !isViewOnly, let stream else { return }
        stream.sendFireAndForget(RFBWireMessage.keyEvent(keysym: keysym, down: down))
    }

    public func sendKeyCombo(keySym: UInt32, modifiers: [UInt32] = []) {
        guard !isViewOnly, let stream else { return }
        var batch = Data()
        for mod in modifiers {
            batch.append(RFBWireMessage.keyEvent(keysym: mod, down: true))
        }
        batch.append(RFBWireMessage.keyEvent(keysym: keySym, down: true))
        batch.append(RFBWireMessage.keyEvent(keysym: keySym, down: false))
        for mod in modifiers.reversed() {
            batch.append(RFBWireMessage.keyEvent(keysym: mod, down: false))
        }
        stream.sendFireAndForget(batch)
    }

    private var heldMacKeys = RFBHeldKeys()

    public func sendMacKey(keyCode: UInt16, action: KeyAction, modifiers: KeyboardModifierFlags) {
        guard !isViewOnly, let stream else { return }
        let events = heldMacKeys.events(keyCode: keyCode, action: action, modifiers: modifiers)
        guard !events.isEmpty else { return }
        stream.sendFireAndForget(events.reduce(into: Data()) {
            $0.append(RFBWireMessage.keyEvent(keysym: $1.sym, down: $1.down))
        })
    }

    public func sendMacKeyTap(keyCode: UInt16, modifiers: KeyboardModifierFlags = []) {
        let shifted = modifiers.contains(.shift)
        guard let sym = RFBKeySymMapper.keySym(forMacKeyCode: keyCode, shifted: shifted) else { return }
        let modSyms = RFBKeySymMapper.modifierKeySyms(for: modifiers)
        sendKeyCombo(keySym: sym, modifiers: modSyms)
    }

    public func sendText(_ text: String) {
        guard !isViewOnly, let stream, !text.isEmpty else { return }
        var batch = Data()
        for scalar in text.unicodeScalars {
            guard let sym = RFBKeySymMapper.keySym(for: scalar) else { continue }
            batch.append(RFBWireMessage.keyEvent(keysym: sym, down: true))
            batch.append(RFBWireMessage.keyEvent(keysym: sym, down: false))
        }
        if !batch.isEmpty {
            stream.sendFireAndForget(batch)
        }
    }

    public func sendClipboard(_ text: String) {
        guard !isViewOnly, let stream else { return }
        stream.sendFireAndForget(RFBWireMessage.clientCutText(text))
    }

    // MARK: - Protocol State Machine

    private func runSession(host: String, port: UInt16, credentials: RFBCredentials) async {
        do {
            // Direct unencrypted RFB is restricted to private LAN, Tailscale, or loopback (SSH tunnel).
            try await RFBNetworkSecurityPolicy.validateDirectRFBHost(host)

            let conn = try RFBConnectionStream(host: host, port: port)
            self.stream = conn
            try await conn.connect(timeoutSeconds: 12)

            // 1. ProtocolVersion handshake (12 bytes: "RFB XXX.YYY\n")
            let versionData = try await conn.readExact(12)
            guard let serverVersion = String(data: versionData, encoding: .ascii),
                  serverVersion.hasPrefix("RFB "),
                  serverVersion.count == 12 else {
                throw RFBClientError.invalidHandshake("not an RFB server")
            }

            let majorStr = serverVersion.dropFirst(4).prefix(3)
            let minorStr = serverVersion.dropFirst(8).prefix(3)
            let major = Int(majorStr) ?? 0
            let minor = Int(minorStr) ?? 0
            guard major >= 3 else {
                throw RFBClientError.unsupportedProtocolVersion(serverVersion.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            // Reply RFB 003.008\n for 3.8+ (including Apple's RFB 003.889), or downgrade for 3.7/3.3.
            let negotiatedMinor: Int
            let replyVersion: String
            if major > 3 || minor >= 8 {
                negotiatedMinor = 8
                replyVersion = "RFB 003.008\n"
            } else if minor == 7 {
                negotiatedMinor = 7
                replyVersion = "RFB 003.007\n"
            } else {
                negotiatedMinor = 3
                replyVersion = "RFB 003.003\n"
            }
            try await conn.send(Data(replyVersion.utf8))

            // 2. Security negotiation
            state = .authenticating
            let chosenSecurity: RFBSecurityType
            if negotiatedMinor >= 7 {
                let countByte = try await conn.readExact(1)[0]
                if countByte == 0 {
                    let reason = try await readRFBString(from: conn)
                    throw RFBAuthError.authenticationRejected(reason)
                }
                let offered = Array(try await conn.readExact(Int(countByte)))
                chosenSecurity = try RFBAuthentication.selectSecurityType(
                    offered: offered,
                    credentials: credentials
                )
                try await conn.send(Data([chosenSecurity.rawValue]))
            } else {
                // RFB 3.3: server sends 4-byte security type directly.
                let secTypeRaw = try await conn.readExact(4).readUInt32BE(at: 0)
                if secTypeRaw == 0 {
                    let reason = try await readRFBString(from: conn)
                    throw RFBAuthError.authenticationRejected(reason)
                }
                chosenSecurity = try RFBAuthentication.selectSecurityType(
                    offered: [UInt8(clamping: secTypeRaw)],
                    credentials: credentials
                )
            }

            // 3. Execute authentication
            switch chosenSecurity {
            case .none:
                break

            case .vncAuth:
                let challenge = try await conn.readExact(16)
                let response = try RFBAuthentication.makeVNCAuthResponse(
                    challenge: challenge,
                    password: credentials.password
                )
                try await conn.send(response)

            case .appleARD:
                let header = try await conn.readExact(4)
                let generator = header.readUInt16BE(at: 0)
                let keyLength = Int(header.readUInt16BE(at: 2))
                guard (64...1024).contains(keyLength) else {
                    throw RFBAuthError.malformedARDParameters
                }
                let prime = try await conn.readExact(keyLength)
                let serverPub = try await conn.readExact(keyLength)
                let params = RFBAuthentication.ARDServerParameters(
                    generator: generator,
                    keyLength: keyLength,
                    prime: prime,
                    serverPublicKey: serverPub
                )
                // Run Diffie-Hellman exponentiation off the main actor so UI stays silky smooth.
                let ardResponse = try await Task.detached(priority: .userInitiated) {
                    try RFBAuthentication.makeARDResponse(
                        parameters: params,
                        username: credentials.username,
                        password: credentials.password
                    )
                }.value
                try await conn.send(ardResponse.wirePayload)

            default:
                throw RFBAuthError.noSupportedSecurityType(offered: [chosenSecurity.rawValue])
            }

            // 4. SecurityResult (RFB 3.8 always sends it; 3.3/3.7 omit it for Security Type None)
            if negotiatedMinor >= 8 || chosenSecurity != .none {
                let resultCode = try await conn.readExact(4).readUInt32BE(at: 0)
                if resultCode != 0 {
                    var reason: String? = nil
                    if negotiatedMinor >= 8 {
                        reason = try? await readRFBString(from: conn)
                    }
                    throw RFBAuthError.authenticationRejected(reason)
                }
            }

            // 5. ClientInit (shared = 1 so existing Mac desktop session stays active)
            try await conn.send(Data([1]))

            // 6. ServerInit
            let initHeader = try await conn.readExact(24)
            let width = Int(initHeader.readUInt16BE(at: 0))
            let height = Int(initHeader.readUInt16BE(at: 2))
            let nameLength = Int(initHeader.readUInt32BE(at: 20))
            let cappedNameLen = min(nameLength, 4096)
            let nameData = try await conn.readExact(cappedNameLen)
            if nameLength > cappedNameLen {
                _ = try await conn.readExact(nameLength - cappedNameLen)
            }
            let serverName = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? host

            let framebuffer = try RFBFramebuffer(width: width, height: height)
            self.activeFramebuffer = framebuffer
            let zrleInflater = try RFBZlibInflater()
            let zlibInflater = try RFBZlibInflater()
            let tightDecoder = try RFBTightDecoder()

            // 7. Negotiate optimal 32-bit BGRX pixel format + encodings.
            // macOS screensharingd picks ZRLE + CopyRect + CursorWithAlpha; Linux/TigerVNC picks Tight + JPEG.
            let pixelFormat = RFBPixelFormat.bgra32Little
            try await conn.send(RFBWireMessage.setPixelFormat(pixelFormat))
            try await conn.send(RFBWireMessage.setEncodings([
                .zrle,
                .tight,
                .zlib,
                .copyRect,
                .raw,
                .jpegQuality6,
                .compressionLevel6,
                .cursorWithAlpha,
                .cursor,
                .extendedDesktopSize,
                .desktopSize,
                .lastRect
            ]))

            self.desktopName = serverName
            self.desktopSize = CGSize(width: width, height: height)
            self.lastPointerX = width / 2
            self.lastPointerY = height / 2
            self.pointerPosition = CGPoint(x: width / 2, y: height / 2)
            self.state = .connected(desktopName: serverName, width: width, height: height)
            self.stats = RFBClientStats(width: width, height: height)

            // 8. Request initial full framebuffer
            try await conn.send(RFBWireMessage.framebufferUpdateRequest(
                incremental: false,
                x: 0,
                y: 0,
                width: UInt16(clamping: width),
                height: UInt16(clamping: height)
            ))

            // 9. Main message receive loop
            var bytesInWindow = 0
            var framesInWindow = 0
            var totalFrames = 0
            var windowStart = ContinuousClock.now

            while !Task.isCancelled {
                let messageType = try await conn.readExact(1)[0]

                switch messageType {
                case 0: // FramebufferUpdate
                    let updateHeader = try await conn.readExact(3)
                    let rectCount = Int(updateHeader.readUInt16BE(at: 1))
                    var frameBytes = 4
                    var resized = false
                    var updatedPixels = false

                    for _ in 0..<rectCount {
                        let rectHeader = try await conn.readExact(12)
                        frameBytes += 12
                        let rx = Int(rectHeader.readUInt16BE(at: 0))
                        let ry = Int(rectHeader.readUInt16BE(at: 2))
                        let rw = Int(rectHeader.readUInt16BE(at: 4))
                        let rh = Int(rectHeader.readUInt16BE(at: 6))
                        let encRaw = rectHeader.readInt32BE(at: 8)

                        let maxCompressedBytes = 32 * 1024 * 1024

                        switch encRaw {
                        case RFBEncoding.raw.rawValue:
                            guard rx + rw <= framebuffer.width, ry + rh <= framebuffer.height else {
                                throw RFBDecoderError.rectOutOfBounds(
                                    x: rx, y: ry, width: rw, height: rh,
                                    fbWidth: framebuffer.width, fbHeight: framebuffer.height
                                )
                            }
                            let byteCount = rw * rh * 4
                            let payload = try await conn.readExact(byteCount)
                            frameBytes += byteCount
                            try framebuffer.applyRaw(x: rx, y: ry, rectWidth: rw, rectHeight: rh, data: payload)
                            updatedPixels = true

                        case RFBEncoding.copyRect.rawValue:
                            let srcCoords = try await conn.readExact(4)
                            frameBytes += 4
                            let srcX = Int(srcCoords.readUInt16BE(at: 0))
                            let srcY = Int(srcCoords.readUInt16BE(at: 2))
                            try framebuffer.applyCopyRect(
                                srcX: srcX,
                                srcY: srcY,
                                dstX: rx,
                                dstY: ry,
                                rectWidth: rw,
                                rectHeight: rh
                            )
                            updatedPixels = true

                        case RFBEncoding.zlib.rawValue:
                            guard rx + rw <= framebuffer.width, ry + rh <= framebuffer.height else {
                                throw RFBDecoderError.rectOutOfBounds(
                                    x: rx, y: ry, width: rw, height: rh,
                                    fbWidth: framebuffer.width, fbHeight: framebuffer.height
                                )
                            }
                            let len = Int(try await conn.readExact(4).readUInt32BE(at: 0))
                            guard len <= maxCompressedBytes else { throw RFBDecoderError.oversizedPayload(len) }
                            let compressed = try await conn.readExact(len)
                            frameBytes += 4 + len
                            let expectedBytes = rw * rh * 4
                            let inflated = try zlibInflater.inflateChunk(
                                compressed,
                                expectedOutputBytes: expectedBytes,
                                maxOutputBytes: expectedBytes + 64
                            )
                            try framebuffer.applyRaw(x: rx, y: ry, rectWidth: rw, rectHeight: rh, data: inflated)
                            updatedPixels = true

                        case RFBEncoding.tight.rawValue:
                            frameBytes += try await tightDecoder.decodeRectangle(
                                x: rx,
                                y: ry,
                                rectWidth: rw,
                                rectHeight: rh,
                                into: framebuffer,
                                readExact: { try await conn.readExact($0) }
                            )
                            updatedPixels = true

                        case RFBEncoding.zrle.rawValue:
                            guard rx + rw <= framebuffer.width, ry + rh <= framebuffer.height else {
                                throw RFBDecoderError.rectOutOfBounds(
                                    x: rx, y: ry, width: rw, height: rh,
                                    fbWidth: framebuffer.width, fbHeight: framebuffer.height
                                )
                            }
                            let len = Int(try await conn.readExact(4).readUInt32BE(at: 0))
                            guard len <= maxCompressedBytes else { throw RFBDecoderError.oversizedPayload(len) }
                            let compressed = try await conn.readExact(len)
                            frameBytes += 4 + len
                            let maxZrleOut = max(rw * rh * 4 + 16_384, 65_536)
                            let inflated = try zrleInflater.inflateChunk(
                                compressed,
                                expectedOutputBytes: rw * rh * 3,
                                maxOutputBytes: maxZrleOut
                            )
                            try framebuffer.applyZRLE(
                                x: rx,
                                y: ry,
                                rectWidth: rw,
                                rectHeight: rh,
                                inflatedData: inflated,
                                cPixelLength: pixelFormat.zrleCPixelLength
                            )
                            updatedPixels = true

                        case RFBEncoding.desktopSize.rawValue:
                            try framebuffer.resize(width: rw, height: rh)
                            self.desktopSize = CGSize(width: rw, height: rh)
                            self.screens = []
                            self.selectedScreenID = nil
                            self.activeCropRect = nil
                            self.state = .connected(desktopName: self.desktopName, width: rw, height: rh)
                            resized = true

                        case RFBEncoding.extendedDesktopSize.rawValue:
                            let screenHeader = try await conn.readExact(4)
                            let screenCount = Int(screenHeader[0])
                            var parsedScreens: [RFBScreen] = []
                            parsedScreens.reserveCapacity(screenCount)
                            for _ in 0..<screenCount {
                                let entry = try await conn.readExact(16)
                                let sid = entry.readUInt32BE(at: 0)
                                let sx = Int(entry.readUInt16BE(at: 4))
                                let sy = Int(entry.readUInt16BE(at: 6))
                                let sw = Int(entry.readUInt16BE(at: 8))
                                let sh = Int(entry.readUInt16BE(at: 10))
                                let sflags = entry.readUInt32BE(at: 12)
                                parsedScreens.append(RFBScreen(id: sid, x: sx, y: sy, width: sw, height: sh, flags: sflags))
                            }
                            if rw > 0 && rh > 0 && (rw != framebuffer.width || rh != framebuffer.height) {
                                try framebuffer.resize(width: rw, height: rh)
                                self.desktopSize = CGSize(width: rw, height: rh)
                                self.state = .connected(desktopName: self.desktopName, width: rw, height: rh)
                                resized = true
                            }
                            let previousCropRect = self.activeCropRect
                            self.screens = parsedScreens
                            if let selectedID = self.selectedScreenID {
                                if let match = parsedScreens.first(where: { $0.id == selectedID }) {
                                    self.activeCropRect = CGRect(x: match.x, y: match.y, width: match.width, height: match.height)
                                } else {
                                    self.selectedScreenID = nil
                                    self.activeCropRect = nil
                                }
                            }
                            if self.activeCropRect != previousCropRect {
                                self.clampOrCenterPointerInVisibleRect()
                                self.latestFrame = framebuffer.makeCGImage(cropRect: self.activeCropRect)
                            }

                        case RFBEncoding.lastRect.rawValue:
                            break

                        case RFBEncoding.cursor.rawValue:
                            guard rw <= 256 && rh <= 256 else {
                                throw RFBDecoderError.oversizedPayload(rw * rh * 4)
                            }
                            let pixelBytes = rw * rh * 4
                            let maskBytes = ((rw + 7) / 8) * rh
                            let pixData = try await conn.readExact(pixelBytes)
                            let maskData = try await conn.readExact(maskBytes)
                            frameBytes += pixelBytes + maskBytes
                            if rw > 0 && rh > 0 {
                                self.cursorImage = RFBCursorDecoder.makeCursorImage(
                                    width: rw,
                                    height: rh,
                                    bgrxPixels: pixData,
                                    bitmask: maskData
                                )
                                self.cursorHotspot = CGPoint(x: rx, y: ry)
                            } else {
                                self.cursorImage = nil
                            }

                        case RFBEncoding.cursorWithAlpha.rawValue:
                            guard rw <= 256 && rh <= 256 else {
                                throw RFBDecoderError.oversizedPayload(rw * rh * 4)
                            }
                            let cursorEnc = try await conn.readExact(4).readInt32BE(at: 0)
                            let pixelBytes = rw * rh * 4
                            let pixData = try await conn.readExact(pixelBytes)
                            frameBytes += 4 + pixelBytes
                            if cursorEnc == 0 && rw > 0 && rh > 0 {
                                self.cursorImage = RFBCursorDecoder.makeAlphaCursorImage(
                                    width: rw,
                                    height: rh,
                                    premultipliedRGBA: pixData
                                )
                                self.cursorHotspot = CGPoint(x: rx, y: ry)
                            } else if rw == 0 || rh == 0 {
                                self.cursorImage = nil
                            }

                        default:
                            throw RFBDecoderError.unsupportedEncoding(encRaw)
                        }

                        if encRaw == RFBEncoding.lastRect.rawValue {
                            break
                        }
                    }

                    if updatedPixels || resized {
                        self.latestFrame = framebuffer.makeCGImage(cropRect: self.activeCropRect)
                    }

                    totalFrames += 1
                    framesInWindow += 1
                    bytesInWindow += frameBytes
                    let now = ContinuousClock.now
                    let elapsed = now - windowStart
                    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                    if seconds >= 1.0 {
                        self.stats = RFBClientStats(
                            width: framebuffer.width,
                            height: framebuffer.height,
                            fps: Double(framesInWindow) / seconds,
                            kbps: (Double(bytesInWindow) * 8.0 / 1000.0) / seconds,
                            framesReceived: totalFrames
                        )
                        framesInWindow = 0
                        bytesInWindow = 0
                        windowStart = now
                    } else if totalFrames == 1 {
                        self.stats.width = framebuffer.width
                        self.stats.height = framebuffer.height
                        self.stats.framesReceived = 1
                    }

                    let throttle = qualityMode.minUpdateIntervalNanoseconds
                    if throttle > 0 {
                        try? await Task.sleep(nanoseconds: throttle)
                    }

                    try await conn.send(RFBWireMessage.framebufferUpdateRequest(
                        incremental: !resized,
                        x: 0,
                        y: 0,
                        width: UInt16(clamping: framebuffer.width),
                        height: UInt16(clamping: framebuffer.height)
                    ))

                case 1: // SetColourMapEntries
                    let hdr = try await conn.readExact(5)
                    let count = Int(hdr.readUInt16BE(at: 3))
                    if count > 0 {
                        _ = try await conn.readExact(count * 6)
                    }

                case 2: // Bell
                    self.onBell?()

                case 3: // ServerCutText
                    _ = try await conn.readExact(3) // padding
                    let rawLen = try await conn.readExact(4).readInt32BE(at: 0)
                    if rawLen < 0 {
                        // ExtendedClipboard packet: length is `-rawLen`. Consume cleanly so framing stays intact.
                        let extLen = Int(-rawLen)
                        if extLen > 0 && extLen <= 16_777_216 {
                            _ = try await conn.readExact(extLen)
                        }
                    } else if rawLen > 0 && rawLen <= 4_194_304 {
                        let textData = try await conn.readExact(Int(rawLen))
                        if let text = String(data: textData, encoding: .utf8)
                            ?? String(data: textData, encoding: .isoLatin1),
                           !text.isEmpty {
                            self.onRemoteClipboard?(text)
                        }
                    }

                case 150: // EndOfContinuousUpdates
                    break

                default:
                    rfbLog.error("Unknown RFB server message type: \(messageType)")
                    throw RFBClientError.invalidHandshake("unknown server message \(messageType)")
                }
            }
        } catch is CancellationError {
            self.state = .disconnected
        } catch {
            if !Task.isCancelled {
                rfbLog.error("RFB session error: \(error.localizedDescription, privacy: .public)")
                self.state = .failed(error.localizedDescription)
            }
        }

        stream?.close()
        stream = nil
    }

    private func readRFBString(from conn: RFBConnectionStream) async throws -> String {
        let len = Int(try await conn.readExact(4).readUInt32BE(at: 0))
        guard len > 0 else { return "" }
        let capped = min(len, 4096)
        let data = try await conn.readExact(capped)
        if len > capped {
            _ = try await conn.readExact(len - capped)
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }
}
