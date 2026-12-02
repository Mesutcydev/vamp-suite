import Combine
import CoreImage
import CoreVideo
import Foundation
import SharedProtocol
import SharedUtilities
import TransportWebRTC

#if canImport(Security)
import Security
#endif
import Network

// MARK: - Vamp Assistant compatibility

/// The Vamp Assistant host is a separate, authenticated HTTP peer. It deliberately does not
/// participate in Vamp's signed WebRTC protocol, so it is kept behind an explicit product
/// boundary rather than being made to look like a Vamp Host in Bonjour discovery.
struct BeetCodeRemoteEndpoint: Equatable, Hashable, Sendable {
    let url: URL
    let pairingCode: String?

    static let defaultPort = 9575

    /// QR links keep Assistant/Companion separate from Sync's WebRTC pairing.
    /// Both HTTP hosts can fall back when their preferred listener is occupied.
    static func parsePairingLink(_ payload: String) throws -> Self {
        let endpoint = try parse(address: payload)
        guard let port = endpoint.url.port,
              (9575...9583).contains(port) || (9675...9683).contains(port) else {
            throw BeetCodeRemoteError.invalidAddress
        }
        guard endpoint.pairingCode != nil else {
            throw BeetCodeRemoteError.invalidPairingCode
        }
        return endpoint
    }

    static func parse(address: String, pairingCode: String? = nil) throws -> Self {
        let candidate = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { throw BeetCodeRemoteError.invalidAddress }
        let withScheme = candidate.contains("://") ? candidate : "http://\(candidate)"
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            throw BeetCodeRemoteError.invalidAddress
        }

        let port = components.port ?? defaultPort
        guard (1...65535).contains(port) else { throw BeetCodeRemoteError.invalidAddress }
        if scheme == "http", !isPrivateHost(host) {
            throw BeetCodeRemoteError.insecurePublicAddress
        }

        let queryCode = components.queryItems?.first(where: { $0.name == "pair" })?.value
        let rawCode = queryCode ?? pairingCode
        let normalizedCode = rawCode.map { String($0.filter { $0 >= "0" && $0 <= "9" }) }
        if let normalizedCode, normalizedCode.count != 6 {
            throw BeetCodeRemoteError.invalidPairingCode
        }

        components.port = port
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw BeetCodeRemoteError.invalidAddress }
        return Self(url: url, pairingCode: normalizedCode)
    }

    /// Whether the link to a typed address is encrypted: HTTPS or a Tailscale address. `nil` while
    /// the text is not a usable address yet. Plain HTTP on a LAN is allowed, but anyone on that
    /// network can read the pairing code, the token and everything sent after it.
    static func usesEncryptedRoute(address: String) -> Bool? {
        guard let endpoint = try? parse(address: address) else { return nil }
        return BeetCodeRemoteClient.isEncryptedRoute(endpoint.url)
    }

    static let unencryptedRouteWarning =
        "This address is not encrypted. Anyone on this network can read the pairing code and everything you do. Use your Mac's Tailscale address for a private link."

    static func savedURL(address: String) throws -> URL {
        try parse(address: address).url
    }

    private static func isPrivateHost(_ host: String) -> Bool {
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if normalized == "localhost"
            || normalized == "127.0.0.1"
            || normalized == "::1"
            || normalized.hasSuffix(".local")
            || normalized.hasSuffix(".ts.net") {
            return true
        }
        if StorePrivateNetworkConnectionPolicy.isTailscaleHost(normalized) { return true }

        let parts = normalized.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10
            || (parts[0] == 100 && (64...127).contains(parts[1])) // Tailscale CGNAT range
            || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 192 && parts[1] == 168)
            || parts[0] == 127
    }
}

enum BeetCodeRemoteError: LocalizedError, Equatable, Sendable {
    case invalidAddress
    case insecurePublicAddress
    case invalidPairingCode
    case notConnected
    case controlUnavailable(String)
    case server(String)
    case invalidResponse
    case invalidResponseReason(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Enter the private Vamp Assistant address shown on your Mac."
        case .insecurePublicAddress:
            return "Plain HTTP is allowed only for a private LAN, Tailscale, or local address."
        case .invalidPairingCode:
            return "Enter the six-digit pairing code shown by Vamp Assistant."
        case .notConnected:
            return "Pair with your Mac first."
        case .controlUnavailable(let message):
            return message
        case .server(let message):
            return message
        case .invalidResponse:
            return "Vamp Assistant returned an unreadable response."
        case .invalidResponseReason(let reason):
            return "Vamp Assistant stream error: \(reason)"
        }
    }
}

struct BeetCodePairResponse: Decodable, Sendable {
    let token: String
    let expiresAt: Double
    let product: String?
}

struct BeetCodeControlStatus: Decodable, Equatable, Sendable {
    let enabled: Bool
    let screenRecording: Bool
    let accessibility: Bool
    let ready: Bool
    let locked: Bool?
    let remoteUnlockEnabled: Bool?
    let remoteUnlockAvailable: Bool?
    let remoteUnlockMessage: String?
    let supportsCursorlessCapture: Bool?
    let supportsAdaptiveSizing: Bool?
    let message: String?
    let displayX: Double?
    let displayY: Double?
    let displayWidth: Double?
    let displayHeight: Double?
    let displays: [BeetCodeRemoteDisplay]?

    /// Vamp Assistant only accepts login passwords over its encrypted Tailscale
    /// route. Older Assistant builds omit these fields and keep the form hidden.
    var shouldOfferRemoteUnlock: Bool {
        locked == true && remoteUnlockAvailable == true
    }
}

struct BeetCodeRemoteDisplay: Decodable, Equatable, Hashable, Identifiable, Sendable {
    let id: UInt32
    let name: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct BeetCodeRemoteApplication: Decodable, Equatable, Hashable, Identifiable, Sendable {
    let windowID: UInt32?
    let bundleIdentifier: String?
    let name: String
    let windowTitle: String?
    let width: Double
    let height: Double
    let isRunning: Bool
    let isActive: Bool
    var iconPNGBase64: String?
    let appliedSizingMode: AppWindowSizingMode?
    let sizingNotice: String?

    static func preservingIcons(
        in incoming: [Self],
        from previous: [Self]
    ) -> [Self] {
        let known = previous.reduce(into: [String: String]()) { icons, app in
            if let encoded = app.iconPNGBase64, !encoded.isEmpty { icons[app.id] = encoded }
        }
        return incoming.map { app in
            var result = app
            if result.iconPNGBase64?.isEmpty ?? true { result.iconPNGBase64 = known[app.id] }
            return result
        }
    }

    var id: String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty { return bundleIdentifier }
        if let windowID { return "window:\(windowID)" }
        return "name:\(name)"
    }

    var streamListID: String { windowID.map { "window:\($0)" } ?? id }

    var detail: String {
        if let windowTitle, !windowTitle.isEmpty, windowTitle != name {
            return "\(windowTitle) · \(Int(width))×\(Int(height))"
        }
        if width > 0, height > 0 { return "\(Int(width))×\(Int(height))" }
        return isRunning ? "Running" : "Installed"
    }

    /// What an app *list* should say about this entry, as opposed to `detail`, which is a
    /// diagnostics string that includes the window's raw pixel dimensions.
    ///
    /// The window title is the useful context for a running app — it distinguishes two windows of
    /// the same app — so it stays. Pixel dimensions are noise in a list and belong in details. An
    /// installed app needs no "Installed · tap to open" narration on every row: the row is already
    /// a button inside an "All Apps" section, so the line is dropped entirely rather than repeated
    /// hundreds of times.
    var listDetail: String? {
        if isActive { return "Active now" }
        if let windowTitle, !windowTitle.isEmpty, windowTitle != name { return windowTitle }
        if isRunning { return "Running" }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case windowID, bundleIdentifier, name, windowTitle, width, height
        case isRunning, isActive, iconPNGBase64
        case appliedSizingMode, sizingNotice
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        windowID = try values.decodeIfPresent(UInt32.self, forKey: .windowID)
        bundleIdentifier = try values.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        name = try values.decode(String.self, forKey: .name)
        windowTitle = try values.decodeIfPresent(String.self, forKey: .windowTitle)
        width = try values.decodeIfPresent(Double.self, forKey: .width) ?? 0
        height = try values.decodeIfPresent(Double.self, forKey: .height) ?? 0
        isRunning = try values.decodeIfPresent(Bool.self, forKey: .isRunning) ?? (windowID != nil)
        isActive = try values.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        iconPNGBase64 = try values.decodeIfPresent(String.self, forKey: .iconPNGBase64)
        appliedSizingMode = try values.decodeIfPresent(AppWindowSizingMode.self, forKey: .appliedSizingMode)
        sizingNotice = try values.decodeIfPresent(String.self, forKey: .sizingNotice)
    }
}

private struct BeetCodeRemoteApplicationsResponse: Decodable, Sendable {
    let applications: [BeetCodeRemoteApplication]
}

private struct BeetCodeRemoteApplicationResponse: Decodable, Sendable {
    let application: BeetCodeRemoteApplication
}

struct BeetCodeDisplayGeometry: Equatable, Sendable {
    let imageWidth: Int
    let imageHeight: Int
    let displayX: Double
    let displayY: Double
    let displayWidth: Double
    let displayHeight: Double
}

struct BeetCodeScreenFrame: Sendable {
    enum Payload: Sendable {
        case h264(data: Data, keyframe: Bool, parameterSets: Data?)
        case jpeg(Data)
    }

    let payload: Payload
    let geometry: BeetCodeDisplayGeometry
}

enum BeetCodeInputCommand: Equatable, Sendable {
    case click(x: Double?, y: Double?, button: String, count: Int)
    case move(x: Double, y: Double)
    case relative(dx: Double, dy: Double)
    case down(button: String)
    case up(button: String)
    case scroll(x: Double?, y: Double?, dx: Double, dy: Double)
    case type(String)
    case key(String, modifiers: [String])

    var isMotion: Bool {
        switch self {
        case .move, .relative, .scroll: return true
        default: return false
        }
    }

    /// Use the primitive button actions for taps. They are also used by drag-lock and are
    /// supported by older Assistant hosts whose synthetic `click` action could acknowledge a
    /// request without producing a usable mouse-down/up pair.
    static func clickSequence(
        x: Double?,
        y: Double?,
        button: String,
        count: Int
    ) -> [Self] {
        var commands: [Self] = []
        if let x, let y { commands.append(.move(x: x, y: y)) }
        for _ in 0..<max(count, 1) {
            commands.append(.down(button: button))
            commands.append(.up(button: button))
        }
        return commands
    }

    func wireBody() -> [String: Any] {
        switch self {
        case let .click(x, y, button, count):
            return Self.body(action: "click", x: x, y: y, button: button, count: count)
        case let .move(x, y):
            return Self.body(action: "move", x: x, y: y)
        case let .relative(dx, dy):
            return Self.body(action: "rel", x: dx, y: dy)
        case let .down(button):
            return Self.body(action: "down", button: button)
        case let .up(button):
            return Self.body(action: "up", button: button)
        case let .scroll(x, y, dx, dy):
            return Self.body(action: "scroll", x: x, y: y, dx: dx, dy: dy)
        case let .type(text):
            return Self.body(action: "type", text: text)
        case let .key(key, modifiers):
            return Self.body(action: "key", key: key, modifiers: modifiers)
        }
    }

    private static func body(
        action: String,
        x: Double? = nil,
        y: Double? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        text: String? = nil,
        key: String? = nil,
        button: String? = nil,
        count: Int? = nil,
        modifiers: [String] = []
    ) -> [String: Any] {
        var result: [String: Any] = ["action": action]
        if let x { result["x"] = x }
        if let y { result["y"] = y }
        if let dx { result["dx"] = dx }
        if let dy { result["dy"] = dy }
        if let text { result["text"] = text }
        if let key { result["key"] = key }
        if let button { result["button"] = button }
        if let count { result["count"] = count }
        if !modifiers.isEmpty { result["modifiers"] = modifiers }
        return result
    }
}

struct BeetCodeAcceptedResponse: Decodable, Sendable {
    let accepted: Bool
    let queued: Bool?
}

/// Additive sizing fields let Companion use Sync's viewport and Original Size contract.
/// Older Assistant hosts continue to receive their required aspect-only request.
struct BeetCodeAppWindowSizingRequest {
    let windowID: UInt32
    let clientViewportAspect: Double
    let viewport: CGSize?
    let sizingMode: AppWindowSizingMode?

    init(windowID: UInt32, clientViewportAspect: Double,
         viewport: CGSize? = nil, sizingMode: AppWindowSizingMode? = nil) throws {
        guard windowID > 0, clientViewportAspect.isFinite,
              (0.25...4).contains(clientViewportAspect) else {
            throw BeetCodeRemoteError.invalidResponse
        }
        if let viewport {
            guard viewport.width.isFinite, viewport.height.isFinite,
                  viewport.width > 0, viewport.height > 0,
                  (0.25...4).contains(Double(viewport.width / viewport.height)) else {
                throw BeetCodeRemoteError.invalidResponse
            }
        }
        self.windowID = windowID
        self.clientViewportAspect = clientViewportAspect
        self.viewport = viewport
        self.sizingMode = sizingMode
    }

    func wireBody() -> [String: Any] {
        var body: [String: Any] = [
            "windowID": windowID,
            "clientViewportAspect": clientViewportAspect,
        ]
        if let viewport {
            body["viewportWidth"] = Double(viewport.width)
            body["viewportHeight"] = Double(viewport.height)
        }
        if let sizingMode { body["sizingMode"] = sizingMode.rawValue }
        return body
    }
}

struct BeetCodeRemoteClient: Sendable {
    let baseURL: URL
    let token: String?

    init(endpoint: BeetCodeRemoteEndpoint, token: String? = nil) {
        self.baseURL = endpoint.url
        self.token = token
    }

    init(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
    }

    func pair(code: String) async throws -> BeetCodePairResponse {
        var request = URLRequest(url: baseURL.appending(path: "api/pair"))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = try JSONSerialization.data(withJSONObject: ["code": code])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await decode(BeetCodePairResponse.self, request: request)
    }

    func controlStatus(timeout: TimeInterval = 15) async throws -> BeetCodeControlStatus {
        try await request("api/control", timeout: timeout)
    }

    func applications() async throws -> [BeetCodeRemoteApplication] {
        let response: BeetCodeRemoteApplicationsResponse = try await request("api/control/apps")
        return response.applications
    }

    func launchApplication(
        bundleIdentifier: String,
        clientViewportAspect: Double? = nil
    ) async throws -> BeetCodeRemoteApplication {
        var body: [String: Any] = ["bundleIdentifier": bundleIdentifier]
        if let clientViewportAspect { body["clientViewportAspect"] = clientViewportAspect }
        let response: BeetCodeRemoteApplicationResponse = try await request(
            "api/control/apps/launch",
            method: "POST",
            body: body,
            timeout: Self.windowResolvingTimeout)
        return response.application
    }

    func quitApplication(bundleIdentifier: String) async throws {
        do {
            let _: BeetCodeAcceptedResponse = try await request(
                "api/control/apps/quit",
                method: "POST",
                body: ["bundleIdentifier": bundleIdentifier],
                timeout: 15)
        } catch BeetCodeRemoteError.server(let message) where message.contains("404") {
            throw BeetCodeRemoteError.server("This Vamp Assistant build cannot close apps yet.")
        }
    }

    func resizeApplication(
        windowID: UInt32,
        clientViewportAspect: Double,
        viewport: CGSize? = nil,
        sizingMode: AppWindowSizingMode? = nil
    ) async throws -> BeetCodeRemoteApplication {
        let sizing = try BeetCodeAppWindowSizingRequest(
            windowID: windowID, clientViewportAspect: clientViewportAspect,
            viewport: viewport, sizingMode: sizingMode)
        let response: BeetCodeRemoteApplicationResponse = try await request(
            "api/control/apps/resize",
            method: "POST",
            body: sizing.wireBody(),
            timeout: Self.windowResolvingTimeout)
        return response.application
    }

    func sendControlBatch(_ commands: [BeetCodeInputCommand]) async throws -> BeetCodeAcceptedResponse {
        guard !commands.isEmpty else { throw BeetCodeRemoteError.invalidResponse }
        let body = ["commands": commands.map { $0.wireBody() }]
        return try await request("api/control/input", method: "POST", body: body)
    }

    /// Remote Unlock sends the Mac's login password. Plain HTTP on a LAN or `.local` address is
    /// readable by anyone on the network and is trusted only by its name, so the password goes out
    /// without further ado only over HTTPS or a Tailscale address (encrypted, and the host is a
    /// tailnet device). The Assistant host also accepts it over its LAN fallback, so a person who
    /// chose that fallback can still send it, after being told it is not encrypted.
    var canSendUnlockPassword: Bool { Self.isEncryptedRoute(baseURL) }

    static func isEncryptedRoute(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "https" { return true }
        guard let host = url.host?.lowercased() else { return false }
        return StorePrivateNetworkConnectionPolicy.isTailscaleHost(host) || host.hasSuffix(".ts.net")
    }

    /// - Parameter allowUnencryptedRoute: set only after the person confirmed that this connection is
    ///   not encrypted.
    func unlockMac(password: String, allowUnencryptedRoute: Bool = false) async throws -> BeetCodeAcceptedResponse {
        guard canSendUnlockPassword || allowUnencryptedRoute else {
            throw BeetCodeRemoteError.controlUnavailable(
                "This connection is not encrypted, so the password was not sent. Connect through Tailscale, or confirm to send it anyway."
            )
        }
        return try await request(
            "api/control/unlock",
            method: "POST",
            body: ["password": password],
            timeout: 8
        )
    }

    func screenStream(
        resolution: String = "1080p",
        displayID: UInt32? = nil,
        windowID: UInt32? = nil,
        // Keep the legacy default safe for callers that do not negotiate cursorless
        // capture. Cursorless clients pass false explicitly after capability negotiation.
        showsCursor: Bool = true
    ) -> AsyncThrowingStream<BeetCodeScreenFrame, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var components = URLComponents(
                        url: baseURL.appending(path: "api/control/screen/stream"),
                        resolvingAgainstBaseURL: false)
                    var queryItems = [URLQueryItem(name: "resolution", value: resolution)]
                    if let displayID {
                        queryItems.append(URLQueryItem(name: "display", value: String(displayID)))
                    }
                    if let windowID {
                        queryItems.append(URLQueryItem(name: "window", value: String(windowID)))
                    }
                    if !showsCursor {
                        queryItems.append(URLQueryItem(name: "cursor", value: "0"))
                    }
                    components?.queryItems = queryItems
                    guard let url = components?.url else { throw BeetCodeRemoteError.invalidAddress }
                    var request = try authorizedRequest(url: url, method: "GET")
                    request.timeoutInterval = 24 * 60 * 60
                    request.setValue("multipart/mixed, multipart/x-mixed-replace, video/avc", forHTTPHeaderField: "Accept")

                    let events = Self.dataEvents(for: try await Self.privateStoreRequest(request))
                    var parser = BeetCodeScreenStreamParser()
                    for try await event in events {
                        try Task.checkCancellation()
                        switch event {
                        case .headers(let response):
                            try parser.configure(response: response)
                        case .data(let data):
                            for frame in try parser.append(data) {
                                continuation.yield(frame)
                            }
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Launching and resizing block on the Mac while it opens the app and then polls
    /// ScreenCaptureKit for a shareable window. A cold start of a heavy app blows straight
    /// past the ordinary request timeout, which is why so many apps used to fail to open.
    private static let windowResolvingTimeout: TimeInterval = 60

    private func request<Response: Decodable>(
        _ path: String,
        method: String = "GET",
        body: [String: Any]? = nil,
        timeout: TimeInterval = 15
    ) async throws -> Response {
        var request = try authorizedRequest(url: baseURL.appending(path: path), method: method)
        request.timeoutInterval = timeout
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return try await decode(Response.self, request: request)
    }

    private func authorizedRequest(url: URL, method: String) throws -> URLRequest {
        guard let token, !token.isEmpty else { throw BeetCodeRemoteError.notConnected }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func decode<Response: Decodable>(_ type: Response.Type, request: URLRequest) async throws -> Response {
        let request = try await Self.privateStoreRequest(request)
        let (data, http) = try await AssistantHTTP.send(request)
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(BeetCodeErrorBody.self, from: data).error)
                ?? "Vamp Assistant request failed (\(http.statusCode))."
            throw BeetCodeRemoteError.server(message)
        }
        do { return try JSONDecoder().decode(Response.self, from: data) }
        catch { throw BeetCodeRemoteError.invalidResponse }
    }

    private enum DataEvent: Sendable {
        case headers(HTTPURLResponse)
        case data(Data)
    }

    private static func privateStoreRequest(_ request: URLRequest) async throws -> URLRequest {
        guard StorePrivateNetworkConnectionPolicy.requiresPrivateNetwork else { return request }
        guard let url = request.url, let host = url.host,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw StorePrivateNetworkConnectionPolicy.NotOnPrivateNetwork()
        }
        components.host = try await StorePrivateNetworkConnectionPolicy.validatedHost(host)
        guard let privateURL = components.url else { throw StorePrivateNetworkConnectionPolicy.NotOnPrivateNetwork() }
        var privateRequest = request
        privateRequest.url = privateURL
        return privateRequest
    }

    /// The streaming response, as head and body events. The Assistant API has no redirects, so none is
    /// followed: doing so would forward the bearer token, or a POST body, to a host the user never
    /// paired with.
    private static func dataEvents(for request: URLRequest) -> AsyncThrowingStream<DataEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in AssistantHTTP.stream(request) {
                        switch event {
                        case .head(let response): continuation.yield(.headers(response))
                        case .body(let data): continuation.yield(.data(data))
                        }
                    }
                    continuation.finish()
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct BeetCodeErrorBody: Decodable {
    let error: String
}

// MARK: - Stream parser

/// Incremental parser for Vamp Assistant's multipart H.264 stream. Keeping this parser pure makes
/// the wire contract testable without a running Mac or a live network connection.
struct BeetCodeScreenStreamParser {
    private enum Mode { case multipart(boundary: String), unwrapped(expected: Int, headers: [String: String]) }

    private var mode: Mode?
    private var buffer = Data()
    private let maxFrameBytes = 24 * 1024 * 1024
    private let maxBufferBytes = 32 * 1024 * 1024

    mutating func configure(response: HTTPURLResponse) throws {
        guard (200..<300).contains(response.statusCode) else {
            throw BeetCodeRemoteError.server("Vamp Assistant stream HTTP \(response.statusCode).")
        }
        let contentType = (response.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if contentType.contains("multipart") {
            guard let boundary = Self.boundary(from: contentType), !boundary.isEmpty else {
                throw BeetCodeRemoteError.invalidResponseReason("the stream boundary is missing")
            }
            mode = .multipart(boundary: boundary)
        } else if contentType.contains("video/avc") || contentType.contains("application/octet-stream") {
            let headers = Self.headerMap(from: response)
            guard let expected = Int(headers["content-length"] ?? ""), expected > 0, expected <= maxFrameBytes else {
                throw BeetCodeRemoteError.invalidResponseReason("bad stream part length")
            }
            mode = .unwrapped(expected: expected, headers: headers)
        } else {
            throw BeetCodeRemoteError.invalidResponseReason("expected H.264 stream, got \(contentType.prefix(80))")
        }
        buffer.removeAll(keepingCapacity: true)
    }

    mutating func append(_ data: Data) throws -> [BeetCodeScreenFrame] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)
        var frames: [BeetCodeScreenFrame] = []
        switch mode {
        case .unwrapped(let expected, let headers):
            guard buffer.count >= expected else { return [] }
            let body = Data(buffer.prefix(expected))
            buffer.removeFirst(expected)
            if let frame = try Self.frame(headers: headers, body: body) { frames.append(frame) }
        case .multipart(let boundary):
            while true {
                switch try consumeMultipart(boundary: boundary) {
                case .needMoreData: return frames
                case .frame(let frame): frames.append(frame)
                case .skip: continue
                case .ended: return frames
                }
            }
        case .none:
            return []
        }
        if buffer.count > maxBufferBytes {
            let marker = Data("--\(boundaryForRecovery)".utf8)
            if let range = buffer.range(of: marker), range.lowerBound > 0 {
                buffer.removeSubrange(0..<range.lowerBound)
            } else {
                buffer.removeAll(keepingCapacity: true)
            }
        }
        return frames
    }

    private var boundaryForRecovery: String {
        if case .multipart(let boundary) = mode { return boundary }
        return "beetframe"
    }

    private enum ConsumeResult {
        case needMoreData
        case frame(BeetCodeScreenFrame)
        case skip
        case ended
    }

    private mutating func consumeMultipart(boundary: String) throws -> ConsumeResult {
        let marker = Data("--\(boundary)".utf8)
        guard let first = buffer.range(of: marker) else {
            if buffer.count > maxBufferBytes { buffer.removeAll(keepingCapacity: true) }
            return .needMoreData
        }
        if first.lowerBound > 0 { buffer.removeSubrange(0..<first.lowerBound) }
        let afterOpen = marker.count
        guard buffer.count > afterOpen else { return .needMoreData }
        if buffer.count >= afterOpen + 2, buffer[afterOpen] == 45, buffer[afterOpen + 1] == 45 {
            return .ended
        }

        let headerStart: Int
        if buffer.count >= afterOpen + 2,
           buffer[afterOpen] == 13,
           buffer[afterOpen + 1] == 10 {
            headerStart = afterOpen + 2
        } else {
            headerStart = afterOpen
        }
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator, in: headerStart..<buffer.count) else {
            return .needMoreData
        }
        let headerData = buffer.subdata(in: headerStart..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            buffer.removeSubrange(0..<min(headerEnd.upperBound, buffer.count))
            return .skip
        }
        let headers = Self.headerMap(from: headerText)
        guard let length = Int(headers["content-length"] ?? ""), length > 0 else {
            buffer.removeSubrange(0..<headerEnd.upperBound)
            return .skip
        }
        guard length <= maxFrameBytes else {
            // Skipping an oversized frame means buffering all of it first. A length far past any
            // real frame is a broken or hostile peer, and `+ length` would overflow near Int.max.
            guard length <= maxFrameBytes * 2 else {
                throw BeetCodeRemoteError.invalidResponseReason("frame too large")
            }
            let end = headerEnd.upperBound + length
            guard buffer.count >= end else { return .needMoreData }
            buffer.removeSubrange(0..<min(end + 2, buffer.count))
            return .skip
        }
        let bodyStart = headerEnd.upperBound
        let bodyEnd = bodyStart + length
        guard buffer.count >= bodyEnd else { return .needMoreData }
        let body = buffer.subdata(in: bodyStart..<bodyEnd)
        var consumed = bodyEnd
        if buffer.count >= consumed + 2, buffer[consumed] == 13, buffer[consumed + 1] == 10 {
            consumed += 2
        }
        buffer.removeSubrange(0..<consumed)
        guard let frame = try Self.frame(headers: headers, body: body) else { return .skip }
        return .frame(frame)
    }

    /// `Int(Double(_))` traps on `nan`, `inf` and anything past Int's range, and these headers come
    /// from the peer.
    private static func headerInt(_ value: String?) -> Int? {
        guard let value, let number = Double(value), number.isFinite, abs(number) <= Double(Int32.max) else { return nil }
        return Int(number)
    }

    private static func frame(headers: [String: String], body: Data) throws -> BeetCodeScreenFrame? {
        let contentType = (headers["content-type"] ?? "video/avc").lowercased()
        let width = Self.headerInt(headers["x-beet-image-width"]) ?? 0
        let height = Self.headerInt(headers["x-beet-image-height"]) ?? 0
        guard (1...8192).contains(width), (1...8192).contains(height), !body.isEmpty else {
            throw BeetCodeRemoteError.invalidResponseReason("invalid frame dimensions")
        }
        let geometry = BeetCodeDisplayGeometry(
            imageWidth: width,
            imageHeight: height,
            displayX: Double(headers["x-beet-display-x"] ?? "") ?? 0,
            displayY: Double(headers["x-beet-display-y"] ?? "") ?? 0,
            displayWidth: max(Double(headers["x-beet-display-width"] ?? "") ?? Double(width), 1),
            displayHeight: max(Double(headers["x-beet-display-height"] ?? "") ?? Double(height), 1))

        if contentType.contains("jpeg") || contentType.contains("jpg") {
            return BeetCodeScreenFrame(payload: .jpeg(body), geometry: geometry)
        }
        guard contentType.contains("video/avc") || contentType.contains("application/octet-stream") else {
            return nil
        }
        let keyframe = ["1", "true", "yes"].contains((headers["x-beet-keyframe"] ?? "0").lowercased())
        let paramsLength = Int(headers["x-beet-params-length"] ?? "0") ?? 0
        let parameterSets: Data?
        let avcc: Data
        if paramsLength > 0 {
            guard paramsLength < body.count else {
                throw BeetCodeRemoteError.invalidResponseReason("invalid H.264 parameter-set length")
            }
            parameterSets = Data(body.prefix(paramsLength))
            avcc = Data(body.dropFirst(paramsLength))
        } else if let encoded = headers["x-beet-parameter-sets"],
                  let decoded = Data(base64Encoded: encoded), !decoded.isEmpty {
            parameterSets = decoded
            avcc = body
        } else {
            parameterSets = nil
            avcc = body
        }
        guard !avcc.isEmpty else { return nil }
        return BeetCodeScreenFrame(payload: .h264(data: avcc, keyframe: keyframe, parameterSets: parameterSets), geometry: geometry)
    }

    private static func boundary(from contentType: String) -> String? {
        for part in contentType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("boundary=") {
                return String(trimmed.dropFirst("boundary=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return nil
    }

    private static func headerMap(from response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let key = key as? String { headers[key.lowercased()] = "\(value)" }
        }
        return headers
    }

    private static func headerMap(from text: String) -> [String: String] {
        var headers: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let name = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        return headers
    }
}

// MARK: - Secure token persistence

enum BeetCodeTokenStore {
    private static let service = "com.mesutcy.remotedesktop.stream.beetcode"

    static func save(_ token: String, for url: URL) throws {
        #if canImport(Security)
        let query = query(for: url)
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw BeetCodeRemoteError.server("The Vamp Assistant token could not be saved securely.")
        }
        #else
        _ = token
        _ = url
        #endif
    }

    static func load(for url: URL) -> String? {
        #if canImport(Security)
        var item = query(for: url)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
        #else
        return nil
        #endif
    }

    static func clear(for url: URL) {
        #if canImport(Security)
        SecItemDelete(query(for: url) as CFDictionary)
        #else
        _ = url
        #endif
    }

    #if canImport(Security)
    private static func query(for url: URL) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: url.absoluteString,
        ]
    }
    #endif
}

// MARK: - H.264/JPEG presentation bridge

@MainActor
final class BeetCodeVideoRendererViewModel: ObservableObject {
    @Published private(set) var latestPixelBuffer: CVPixelBuffer?
    @Published private(set) var geometry: BeetCodeDisplayGeometry?
    @Published private(set) var isReceiving = false
    @Published private(set) var lastError: String?
    /// Rolling decoded frame rate, recomputed about once a second. Nil until the
    /// first full window has elapsed, so a session-stats readout can show "—"
    /// rather than a misleading number from a partial sample.
    @Published private(set) var framesPerSecond: Double?

    private let decoder = VideoFrameDecoder()
    private var streamTask: Task<Void, Never>?
    private var sequence: UInt64 = 0
    private var acceptingFrames = false
    private var frameRateWindowStart: TimeInterval?
    private var frameRateWindowCount = 0

    private var receiveGeneration: UInt64 = 0

    /// A one-second counting window, not a smoothed estimator. Good
    /// enough to tell a healthy stream from a stalled one, which is all the
    /// readout claims.
    private(set) var lastDecodedAt: TimeInterval?

    private func noteDecodedFrame() {
        lastDecodedAt = ProcessInfo.processInfo.systemUptime
        let now = ProcessInfo.processInfo.systemUptime
        guard let start = frameRateWindowStart else {
            frameRateWindowStart = now
            frameRateWindowCount = 1
            return
        }
        frameRateWindowCount += 1
        let elapsed = now - start
        guard elapsed >= 1 else { return }
        framesPerSecond = Double(frameRateWindowCount) / elapsed
        frameRateWindowStart = now
        frameRateWindowCount = 0
    }

    private func installFrameHandler() {
        receiveGeneration &+= 1
        let generation = receiveGeneration
        decoder.onDecodedFrame = { [weak self] pixelBuffer, _ in
            Task { @MainActor [weak self] in
                guard let self, self.acceptingFrames, self.receiveGeneration == generation else { return }
                self.latestPixelBuffer = pixelBuffer
                self.noteDecodedFrame()
            }
        }
    }

    func start(
        client: BeetCodeRemoteClient,
        resolution: String = "1080p",
        displayID: UInt32? = nil,
        windowID: UInt32? = nil,
        // Local cursor overlay callers pass the negotiated value explicitly. Keep the
        // default safe for older callers and hosts.
        showsCursor: Bool = true
    ) {
        stop()
        lastError = nil
        installFrameHandler()
        acceptingFrames = true
        streamTask = Task { [weak self] in
            guard let self else { return }
            var retry = 0
            while !Task.isCancelled {
                var receivedFrame = false
                do {
                    let stream = client.screenStream(
                        resolution: resolution,
                        displayID: displayID,
                        windowID: windowID,
                        showsCursor: showsCursor)
                    for try await frame in stream {
                        guard !Task.isCancelled else { return }
                        receivedFrame = true
                        retry = 0
                        self.lastError = nil
                        if let previous = self.geometry,
                           previous.imageWidth != frame.geometry.imageWidth || previous.imageHeight != frame.geometry.imageHeight
                            || previous.displayWidth != frame.geometry.displayWidth || previous.displayHeight != frame.geometry.displayHeight {
                            self.latestPixelBuffer = nil
                            self.lastDecodedAt = nil
                            self.decoder.stopDecoding()
                            self.installFrameHandler()
                        }
                        self.geometry = frame.geometry
                        self.isReceiving = true
                        switch frame.payload {
                        case let .h264(data, keyframe, parameterSets):
                            self.sequence &+= 1
                            self.decoder.decodeAsync(VideoFrameData(
                                codec: .h264,
                                data: data,
                                isKeyframe: keyframe,
                                presentationTimestamp: ProcessInfo.processInfo.systemUptime,
                                width: frame.geometry.imageWidth,
                                height: frame.geometry.imageHeight,
                                sequenceNumber: self.sequence,
                                parameterSets: parameterSets))
                        case let .jpeg(data):
                            if let pixelBuffer = Self.pixelBuffer(from: data) {
                                self.latestPixelBuffer = pixelBuffer
                                self.noteDecodedFrame()
                            }
                        }
                    }
                    guard !Task.isCancelled else { return }
                    throw BeetCodeRemoteError.controlUnavailable("Vamp Assistant ended the stream.")
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    self.isReceiving = false
                    self.latestPixelBuffer = nil
                    self.lastDecodedAt = nil
                    self.framesPerSecond = nil
                    self.frameRateWindowStart = nil
                    self.frameRateWindowCount = 0
                    self.lastError = receivedFrame
                        ? "Connection interrupted. Reconnecting…"
                        : "Waiting for Vamp Assistant… \(error.localizedDescription)"
                    self.decoder.stopDecoding()
                    self.installFrameHandler()
                    retry = min(retry + 1, 5)
                    let delay = UInt64(min(pow(2.0, Double(retry - 1)), 8) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: delay)
                }
            }
        }
    }

    func stop() {
        acceptingFrames = false
        lastDecodedAt = nil
        streamTask?.cancel()
        streamTask = nil
        decoder.stopDecoding()
        latestPixelBuffer = nil
        geometry = nil
        isReceiving = false
        framesPerSecond = nil
        frameRateWindowStart = nil
        frameRateWindowCount = 0
    }

    private static let jpegCIContext = CIContext(options: [.useSoftwareRenderer: false])

    private static func pixelBuffer(from data: Data) -> CVPixelBuffer? {
        guard let image = CIImage(data: data), image.extent.width > 0, image.extent.height > 0 else { return nil }
        let width = Int(image.extent.width.rounded())
        let height = Int(image.extent.height.rounded())
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer) == kCVReturnSuccess,
            let pixelBuffer else { return nil }
        jpegCIContext.render(image, to: pixelBuffer)
        return pixelBuffer
    }
}

// MARK: - HTTP over Network.framework

/// A small HTTP/1.1 client for the Vamp Assistant API.
///
/// URLSession cannot carry this traffic without switching App Transport Security off for the whole
/// app. A run in the iOS simulator showed that plain HTTP to a Tailscale address (100.x) is refused
/// under every narrower setting, and that `NSAllowsLocalNetworking` even cancels the arbitrary-loads
/// allowance for it. Network.framework is not subject to ATS, so the app-wide exception can go.
///
/// The Assistant host speaks plain HTTP/1.1: JSON with `Content-Length`, and a chunked,
/// `Connection: close` screen stream. This client handles exactly that, plus bodies that end when the
/// connection closes and interim 1xx responses. It never follows a redirect, sends no cookies and
/// ignores proxies. Keep-alive connections are reused for the small, frequent input requests, because
/// opening a new TCP connection for every pointer event would add a round trip to each of them.
enum AssistantHTTP {
    enum Event: Sendable {
        case head(HTTPURLResponse)
        case body(Data)
    }

    static let maxHeadBytes = 64 * 1024
    static let maxBufferedBodyBytes = 64 * 1024 * 1024
    /// The host closes a keep-alive connection that has been idle for 30 s. Stay well inside that.
    static let maxPooledIdleAge: TimeInterval = 10

    /// The whole response, for requests that return JSON.
    static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var head: HTTPURLResponse?
        var body = Data()
        for try await event in stream(request, reuse: true) {
            switch event {
            case .head(let response):
                head = response
            case .body(let data):
                body.append(data)
                if body.count > maxBufferedBodyBytes { throw URLError(.dataLengthExceedsMaximum) }
            }
        }
        guard let head else { throw URLError(.badServerResponse) }
        return (body, head)
    }

    /// The response as it arrives. `request.timeoutInterval` is the time allowed without any bytes.
    static func stream(_ request: URLRequest, reuse: Bool = false) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let exchange: Exchange
            do {
                exchange = try Exchange(
                    request: request,
                    reuse: reuse,
                    emit: { continuation.yield($0) },
                    finish: { continuation.finish(throwing: $0) }
                )
            } catch {
                continuation.finish(throwing: error)
                return
            }
            continuation.onTermination = { _ in exchange.cancel() }
            exchange.start()
        }
    }

    // MARK: Request

    struct Target: Sendable {
        let url: URL
        let host: String
        let port: UInt16
        let secure: Bool

        var poolKey: String { "\(secure ? "https" : "http")://\(host.lowercased()):\(port)" }
    }

    static func target(for request: URLRequest) throws -> Target {
        guard let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { throw URLError(.badURL) }
        let secure = scheme == "https"
        return Target(url: url, host: host, port: UInt16(clamping: url.port ?? (secure ? 443 : 80)), secure: secure)
    }

    /// The request as bytes. A header or value that could split the request is refused.
    static func serialize(_ request: URLRequest, keepAlive: Bool) throws -> Data {
        let destination = try target(for: request)
        guard let components = URLComponents(url: destination.url, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { path += "?" + query }
        let method = (request.httpMethod ?? "GET").uppercased()
        guard !method.isEmpty, method.allSatisfy({ $0.isASCII && $0.isLetter }) else { throw URLError(.badURL) }

        var hostHeader = destination.host.contains(":") ? "[\(destination.host)]" : destination.host
        if let explicitPort = destination.url.port, explicitPort != (destination.secure ? 443 : 80) {
            hostHeader += ":\(explicitPort)"
        }
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(hostHeader)", "Connection: \(keepAlive ? "keep-alive" : "close")"]
        let controlled: Set<String> = ["host", "connection", "content-length", "transfer-encoding", "accept-encoding", "expect"]
        var hasAccept = false
        for (name, value) in (request.allHTTPHeaderFields ?? [:]).sorted(by: { $0.key < $1.key }) {
            let lowered = name.lowercased()
            guard !controlled.contains(lowered) else { continue }
            let unsafe = CharacterSet(charactersIn: "\r\n\0")
            guard !name.isEmpty, name.rangeOfCharacter(from: unsafe.union(CharacterSet(charactersIn: ": \t"))) == nil,
                  value.rangeOfCharacter(from: unsafe) == nil else { throw URLError(.badURL) }
            if lowered == "accept" { hasAccept = true }
            lines.append("\(name): \(value)")
        }
        if !hasAccept { lines.append("Accept: */*") }
        lines.append("Accept-Encoding: identity")
        let body = request.httpBody
        if let body {
            lines.append("Content-Length: \(body.count)")
        } else if ["POST", "PUT", "PATCH"].contains(method) {
            lines.append("Content-Length: 0")
        }
        var bytes = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body { bytes.append(body) }
        return bytes
    }

    // MARK: Response parser

    /// Incremental HTTP/1.1 response parser. Pure, so the wire handling is testable without a socket.
    struct Parser {
        enum Step {
            case head(HTTPURLResponse)
            case body(Data)
        }

        private enum Phase: Equatable {
            case head
            case fixed(Int)
            case chunkSize
            case chunkData(Int)
            case chunkEnd
            case trailers
            case untilClose
            case done
        }

        private var phase = Phase.head
        private var buffer = Data()
        private let url: URL
        private let isHeadRequest: Bool
        private var keepAliveAllowed = false
        private(set) var reusable = false

        init(url: URL, isHeadRequest: Bool = false) {
            self.url = url
            self.isHeadRequest = isHeadRequest
        }

        var isFinished: Bool { phase == .done }

        /// Drops the first `count` bytes. `Data.removeFirst` would leave a slice that no longer starts
        /// at index 0, which every index used below assumes, so rebuild it instead.
        private mutating func consume(_ count: Int) {
            buffer = Data(buffer.dropFirst(count))
        }

        mutating func feed(_ data: Data) throws -> [Step] {
            buffer.append(data)
            var steps: [Step] = []
            while true {
                switch phase {
                case .head:
                    guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                        if buffer.count > AssistantHTTP.maxHeadBytes { throw URLError(.dataLengthExceedsMaximum) }
                        return steps
                    }
                    let headBytes = buffer.subdata(in: 0..<end.lowerBound)
                    consume(end.upperBound)
                    let (status, version, headers) = try Self.parseHead(headBytes)
                    // An interim response (100 Continue, 102, 103) is followed by the real one.
                    if (100..<200).contains(status), status != 101 { continue }
                    guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: version, headerFields: headers) else {
                        throw URLError(.badServerResponse)
                    }
                    steps.append(.head(response))
                    let connection = response.value(forHTTPHeaderField: "Connection")?.lowercased() ?? ""
                    keepAliveAllowed = version == "HTTP/1.1" && !connection.contains("close")
                    let transfer = response.value(forHTTPHeaderField: "Transfer-Encoding")?.lowercased() ?? ""
                    if isHeadRequest || status == 204 || status == 304 || status == 101 {
                        phase = .done
                        reusable = keepAliveAllowed
                    } else if transfer.contains("chunked") {
                        phase = .chunkSize
                    } else if let length = response.value(forHTTPHeaderField: "Content-Length").flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                        guard length >= 0 else { throw URLError(.badServerResponse) }
                        if length == 0 {
                            phase = .done
                            reusable = keepAliveAllowed
                        } else {
                            phase = .fixed(length)
                        }
                    } else {
                        phase = .untilClose
                    }

                case .fixed(let remaining):
                    guard !buffer.isEmpty else { return steps }
                    let take = min(remaining, buffer.count)
                    steps.append(.body(buffer.prefix(take)))
                    consume(take)
                    if take == remaining {
                        phase = .done
                        reusable = keepAliveAllowed
                    } else {
                        phase = .fixed(remaining - take)
                    }

                case .untilClose:
                    if !buffer.isEmpty {
                        steps.append(.body(buffer))
                        buffer.removeAll(keepingCapacity: true)
                    }
                    return steps

                case .chunkSize:
                    guard let end = buffer.range(of: Data("\r\n".utf8)) else {
                        if buffer.count > 1024 { throw URLError(.badServerResponse) }
                        return steps
                    }
                    let line = String(decoding: buffer.subdata(in: 0..<end.lowerBound), as: UTF8.self)
                    consume(end.upperBound)
                    let sizeText = line.split(separator: ";", maxSplits: 1).first.map(String.init)?
                        .trimmingCharacters(in: .whitespaces) ?? ""
                    guard let size = Int(sizeText, radix: 16), size >= 0, size <= AssistantHTTP.maxBufferedBodyBytes else {
                        throw URLError(.badServerResponse)
                    }
                    phase = size == 0 ? .trailers : .chunkData(size)

                case .chunkData(let remaining):
                    guard !buffer.isEmpty else { return steps }
                    let take = min(remaining, buffer.count)
                    steps.append(.body(buffer.prefix(take)))
                    consume(take)
                    phase = take == remaining ? .chunkEnd : .chunkData(remaining - take)

                case .chunkEnd:
                    guard buffer.count >= 2 else { return steps }
                    guard buffer.prefix(2) == Data("\r\n".utf8) else { throw URLError(.badServerResponse) }
                    consume(2)
                    phase = .chunkSize

                case .trailers:
                    guard let end = buffer.range(of: Data("\r\n".utf8)) else {
                        if buffer.count > AssistantHTTP.maxHeadBytes { throw URLError(.badServerResponse) }
                        return steps
                    }
                    let isLast = end.lowerBound == 0
                    consume(end.upperBound)
                    if isLast {
                        phase = .done
                        reusable = keepAliveAllowed
                    }

                case .done:
                    return steps
                }
            }
        }

        /// The peer closed the connection. That ends a body with no length; anywhere else it is an error.
        mutating func endOfStream() throws -> [Step] {
            switch phase {
            case .untilClose:
                phase = .done
                return []
            case .done:
                return []
            default:
                throw URLError(.networkConnectionLost)
            }
        }

        private static func parseHead(_ bytes: Data) throws -> (Int, String, [String: String]) {
            let text = String(decoding: bytes, as: UTF8.self)
            var lines = text.components(separatedBy: "\r\n")
            guard !lines.isEmpty else { throw URLError(.badServerResponse) }
            let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), let status = Int(statusLine[1]),
                  (100...599).contains(status) else { throw URLError(.badServerResponse) }
            var headers: [String: String] = [:]
            for line in lines where !line.isEmpty {
                guard let colon = line.firstIndex(of: ":") else { throw URLError(.badServerResponse) }
                let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { throw URLError(.badServerResponse) }
                headers[name] = headers[name].map { $0 + ", " + value } ?? value
            }
            return (status, String(statusLine[0]), headers)
        }
    }

    // MARK: Errors

    /// Whether a `.waiting` error means the connection cannot succeed, rather than "not yet".
    static func isDefinitive(_ error: NWError) -> Bool {
        switch error {
        case .posix(let posix): return [.ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH].contains(posix)
        case .dns: return true
        default: return false
        }
    }

    /// Callers branch on `URLError` codes (cancelled, timed out, cannot connect), so keep those.
    static func urlError(for error: NWError) -> URLError {
        let code: URLError.Code
        switch error {
        case .posix(let posix):
            switch posix {
            case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .EADDRNOTAVAIL: code = .cannotConnectToHost
            case .ETIMEDOUT: code = .timedOut
            case .ENETDOWN, .ENOTCONN: code = .notConnectedToInternet
            case .ECONNRESET, .ECONNABORTED, .EPIPE: code = .networkConnectionLost
            default: code = .cannotConnectToHost
            }
        case .dns(let dnsError):
            // -65570 is "policy denied": the local-network permission was refused.
            code = dnsError == -65570 ? .notConnectedToInternet : .cannotFindHost
        case .tls:
            code = .secureConnectionFailed
        default:
            code = .cannotConnectToHost
        }
        return URLError(code, userInfo: [NSUnderlyingErrorKey: error as NSError])
    }

    // MARK: Connection pool

    /// Idle keep-alive connections, kept briefly for the next request to the same host.
    final class Pool: @unchecked Sendable {
        static let shared = Pool()
        private let lock = NSLock()
        private var idle: [String: [(connection: NWConnection, since: Date)]] = [:]

        func take(key: String) -> NWConnection? {
            lock.lock()
            defer { lock.unlock() }
            let now = Date()
            while var entries = idle[key], let last = entries.popLast() {
                idle[key] = entries.isEmpty ? nil : entries
                if now.timeIntervalSince(last.since) <= AssistantHTTP.maxPooledIdleAge, last.connection.state == .ready {
                    return last.connection
                }
                last.connection.cancel()
            }
            return nil
        }

        func put(_ connection: NWConnection, key: String) {
            connection.stateUpdateHandler = nil
            lock.lock()
            defer { lock.unlock() }
            let now = Date()
            var entries = (idle[key] ?? []).filter { entry in
                let fresh = now.timeIntervalSince(entry.since) <= AssistantHTTP.maxPooledIdleAge
                if !fresh { entry.connection.cancel() }
                return fresh
            }
            entries.append((connection, now))
            while entries.count > 2 { entries.removeFirst().connection.cancel() }
            idle[key] = entries
        }
    }

    // MARK: Exchange

    /// One request and its response over one connection (a pooled one when allowed).
    private final class Exchange: @unchecked Sendable {
        private let queue = DispatchQueue(label: "vamp.assistant.http")
        private let destination: Target
        private let requestBytes: Data
        private let isHeadRequest: Bool
        private let reuse: Bool
        private let idleTimeout: TimeInterval
        private let emit: @Sendable (Event) -> Void
        private let finishStream: @Sendable (Error?) -> Void

        private var connection: NWConnection?
        private var parser: Parser
        private var finished = false
        private var sentRequest = false
        private var receivedBytes = false
        private var usedPooledConnection = false
        private var idleTimer: DispatchSourceTimer?

        init(request: URLRequest, reuse: Bool,
             emit: @escaping @Sendable (Event) -> Void, finish: @escaping @Sendable (Error?) -> Void) throws {
            destination = try AssistantHTTP.target(for: request)
            requestBytes = try AssistantHTTP.serialize(request, keepAlive: reuse)
            isHeadRequest = (request.httpMethod ?? "GET").uppercased() == "HEAD"
            self.reuse = reuse
            idleTimeout = request.timeoutInterval > 0 ? request.timeoutInterval : 60
            self.emit = emit
            self.finishStream = finish
            parser = Parser(url: destination.url, isHeadRequest: isHeadRequest)
        }

        func start() {
            queue.async { self.begin(allowPooled: self.reuse) }
        }

        func cancel() {
            queue.async {
                guard !self.finished else { return }
                self.finished = true
                self.idleTimer?.cancel()
                self.connection?.stateUpdateHandler = nil
                self.connection?.cancel()
            }
        }

        // MARK: Lifecycle (all on `queue`)

        private func begin(allowPooled: Bool) {
            sentRequest = false
            receivedBytes = false
            parser = Parser(url: destination.url, isHeadRequest: isHeadRequest)
            armIdleTimer()
            if allowPooled, let pooled = Pool.shared.take(key: destination.poolKey) {
                usedPooledConnection = true
                attach(pooled)
                sendRequest(on: pooled)
            } else {
                usedPooledConnection = false
                let fresh = makeConnection()
                attach(fresh)
                fresh.start(queue: queue)
            }
        }

        private func makeConnection() -> NWConnection {
            let tcp = NWProtocolTCP.Options()
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            tcp.keepaliveInterval = 5
            tcp.keepaliveCount = 3
            tcp.noDelay = true
            let parameters = NWParameters(tls: destination.secure ? NWProtocolTLS.Options() : nil, tcp: tcp)
            return NWConnection(
                host: NWEndpoint.Host(destination.host),
                port: NWEndpoint.Port(rawValue: destination.port) ?? 80,
                using: parameters
            )
        }

        private func attach(_ candidate: NWConnection) {
            connection = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate else { return }
                self.queue.async { self.handle(state, for: candidate) }
            }
        }

        private func handle(_ state: NWConnection.State, for candidate: NWConnection) {
            guard !finished, candidate === connection else { return }
            switch state {
            case .ready:
                sendRequest(on: candidate)
            case .failed(let error):
                connectionFailed(AssistantHTTP.urlError(for: error))
            case .waiting(let error):
                // `.waiting` can be a passing state (the local-network permission prompt, a path that
                // is about to come up), and the rest of the app treats it that way. A refusal or an
                // unreachable address is final, so fail at once, as URLSession does; anything else is
                // left to the request's own timeout.
                if AssistantHTTP.isDefinitive(error) { connectionFailed(AssistantHTTP.urlError(for: error)) }
            default:
                break
            }
        }

        private func sendRequest(on candidate: NWConnection) {
            guard !sentRequest, candidate === connection else { return }
            sentRequest = true
            candidate.send(content: requestBytes, completion: .contentProcessed { [weak self] error in
                guard let self, let error else { return }
                self.queue.async { if candidate === self.connection { self.connectionFailed(AssistantHTTP.urlError(for: error)) } }
            })
            receive(on: candidate)
        }

        private func receive(on candidate: NWConnection) {
            candidate.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                self.queue.async { self.didReceive(data, isComplete: isComplete, error: error, from: candidate) }
            }
        }

        private func didReceive(_ data: Data?, isComplete: Bool, error: NWError?, from candidate: NWConnection) {
            guard !finished, candidate === connection else { return }
            if let data, !data.isEmpty {
                receivedBytes = true
                armIdleTimer()
                do {
                    for step in try parser.feed(data) {
                        switch step {
                        case .head(let response): emit(.head(response))
                        case .body(let bytes): emit(.body(bytes))
                        }
                    }
                } catch {
                    fail(error)
                    return
                }
                if parser.isFinished {
                    complete()
                    return
                }
            }
            if let error {
                connectionFailed(AssistantHTTP.urlError(for: error))
            } else if isComplete {
                do {
                    _ = try parser.endOfStream()
                    complete()
                } catch {
                    connectionFailed(error)
                }
            } else {
                receive(on: candidate)
            }
        }

        private func complete() {
            guard !finished else { return }
            finished = true
            idleTimer?.cancel()
            if reuse, parser.reusable, let connection {
                Pool.shared.put(connection, key: destination.poolKey)
            } else {
                connection?.stateUpdateHandler = nil
                connection?.cancel()
            }
            finishStream(nil)
        }

        /// A reused connection that the host had already closed fails before any byte comes back.
        /// That is not an answer, so try once on a fresh connection.
        private func connectionFailed(_ error: Error) {
            guard !finished else { return }
            if usedPooledConnection, !receivedBytes {
                connection?.stateUpdateHandler = nil
                connection?.cancel()
                begin(allowPooled: false)
                return
            }
            fail(error)
        }

        private func fail(_ error: Error) {
            guard !finished else { return }
            finished = true
            idleTimer?.cancel()
            connection?.stateUpdateHandler = nil
            connection?.cancel()
            finishStream(error)
        }

        private func armIdleTimer() {
            idleTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + idleTimeout)
            timer.setEventHandler { [weak self] in self?.fail(URLError(.timedOut)) }
            idleTimer = timer
            timer.resume()
        }
    }
}
