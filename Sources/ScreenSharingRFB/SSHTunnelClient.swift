import CryptoKit
import Foundation
import Network
import Security
import os

private let sshLog = Logger(subsystem: "com.mesutcy.remotedesktop", category: "SSHTunnel")

public enum SSHTunnelError: LocalizedError, Sendable {
    case invalidEndpoint(String)
    case connectionFailed(String)
    case handshakeFailed(String)
    case hostKeyMismatch(expected: String, actual: String)
    case authenticationFailed
    case channelOpenFailed(String)
    case listenerFailed(String)
    case rekeyRequired
    case closed

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let v): return "Invalid SSH server address: \(v)."
        case .connectionFailed(let msg): return "SSH connection failed: \(msg)"
        case .handshakeFailed(let msg): return "SSH handshake failed: \(msg)"
        case .hostKeyMismatch(let expected, let actual):
            return "SSH host key changed! Expected \(expected), got \(actual). Connection blocked for safety."
        case .authenticationFailed:
            return "SSH sign-in failed. Make sure your Vamp Control public key is in ~/.ssh/authorized_keys on the Mac (or verify your SSH password)."
        case .channelOpenFailed(let msg):
            return "SSH port forward to Screen Sharing was refused: \(msg)"
        case .listenerFailed(let msg):
            return "Could not start local tunnel listener: \(msg)"
        case .rekeyRequired:
            return "The SSH session requested key renegotiation (rekey). Reconnect to continue securely."
        case .closed:
            return "The SSH tunnel closed."
        }
    }
}

/// Thread-safe one-shot wrapper for bridging Network.framework callbacks to Swift continuations
/// with structured task cancellation support.
private final class SSHContinuationGate<T: Sendable>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        let shouldResume = lock.withLock { finished -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard shouldResume else { return false }
        continuation.resume(with: result)
        return true
    }
}

/// Tracks the SSH channel remote send window (`SSH_MSG_CHANNEL_OPEN_CONFIRMATION` +
/// `SSH_MSG_CHANNEL_WINDOW_ADJUST` msg 93) with backpressure and cancellation safety.
private final class SSHRemoteWindow: Sendable {
    private struct Waiter {
        let id: UUID
        let maxBytes: Int
        let gate: SSHContinuationGate<Int>
    }

    private struct State {
        var available: UInt64 = 0
        var closed = false
        var waiters: [Waiter] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func reset(initialWindow: UInt32) {
        let stale = state.withLock { s -> [Waiter] in
            s.available = UInt64(initialWindow)
            s.closed = false
            let w = s.waiters
            s.waiters.removeAll()
            return w
        }
        for waiter in stale {
            waiter.gate.finish(.failure(SSHTunnelError.closed))
        }
    }

    func add(_ delta: UInt32) {
        guard delta > 0 else { return }
        let ready: [(SSHContinuationGate<Int>, Int)] = state.withLock { s in
            guard !s.closed else { return [] }
            let sum = s.available.saturatingAdd(UInt64(delta))
            s.available = min(sum, UInt64(UInt32.max))
            var woken: [(SSHContinuationGate<Int>, Int)] = []
            while s.available > 0, !s.waiters.isEmpty {
                let waiter = s.waiters.removeFirst()
                let grant = Int(min(UInt64(waiter.maxBytes), s.available))
                s.available -= UInt64(grant)
                woken.append((waiter.gate, grant))
            }
            return woken
        }
        for (gate, grant) in ready {
            gate.finish(.success(grant))
        }
    }

    func consume(upTo maxBytes: Int) async throws -> Int {
        guard maxBytes > 0 else { return 0 }
        let waiterID = UUID()
        let holder = OSAllocatedUnfairLock<SSHContinuationGate<Int>?>(initialState: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
                let gate = SSHContinuationGate(cont)
                holder.withLock { $0 = gate }

                let immediate: Result<Int, Error>? = state.withLock { s in
                    if s.closed { return .failure(SSHTunnelError.closed) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if s.available > 0 {
                        let grant = Int(min(UInt64(maxBytes), s.available))
                        s.available -= UInt64(grant)
                        return .success(grant)
                    }
                    s.waiters.append(Waiter(id: waiterID, maxBytes: maxBytes, gate: gate))
                    return nil
                }

                if let immediate {
                    gate.finish(immediate)
                }
            }
        } onCancel: {
            let removedGate: SSHContinuationGate<Int>? = state.withLock { s in
                if let idx = s.waiters.firstIndex(where: { $0.id == waiterID }) {
                    return s.waiters.remove(at: idx).gate
                }
                return nil
            }
            if let removedGate {
                removedGate.finish(.failure(CancellationError()))
            } else {
                holder.withLock { $0 }?.finish(.failure(CancellationError()))
            }
        }
    }

    func close() {
        let pending = state.withLock { s -> [Waiter] in
            s.closed = true
            s.available = 0
            let w = s.waiters
            s.waiters.removeAll()
            return w
        }
        for waiter in pending {
            waiter.gate.finish(.failure(SSHTunnelError.closed))
        }
    }
}

private extension UInt64 {
    func saturatingAdd(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? UInt64.max : sum
    }
}

/// Serializes outbound SSH packet framing, AES-256-GCM encryption, and 64-bit nonce increment
/// so concurrent channel data and window-adjust sends can never race or reorder on the wire.
private actor SSHOutboundWriter {
    private var connection: NWConnection?
    private var isEncrypted = false
    private var key: SymmetricKey?
    private var iv = [UInt8](repeating: 0, count: 12)

    func attach(_ connection: NWConnection) {
        self.connection = connection
    }

    func detach() {
        self.connection = nil
    }

    func enableEncryption(key: SymmetricKey, iv: [UInt8]) {
        self.key = key
        self.iv = iv
        self.isEncrypted = true
    }

    func sendRaw(_ data: Data) async throws {
        guard let conn = connection else { throw SSHTunnelError.closed }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let gate = SSHContinuationGate(cont)
                if Task.isCancelled {
                    gate.finish(.failure(CancellationError()))
                    return
                }
                conn.send(content: data, completion: .contentProcessed { err in
                    if let err {
                        gate.finish(.failure(SSHTunnelError.connectionFailed(err.localizedDescription)))
                    } else {
                        gate.finish(.success(()))
                    }
                })
            }
        } onCancel: {
            conn.cancel()
        }
    }

    func sendPacket(_ payload: Data) async throws {
        if !isEncrypted {
            let blockSize = 8
            let unpadded = 4 + 1 + payload.count
            var padLen = blockSize - (unpadded % blockSize)
            if padLen < 4 { padLen += blockSize }
            var padding = [UInt8](repeating: 0, count: padLen)
            _ = SecRandomCopyBytes(kSecRandomDefault, padLen, &padding)

            let packetLen = UInt32(1 + payload.count + padLen)
            var frame = Data(capacity: 4 + Int(packetLen))
            frame.appendBigEndian(packetLen)
            frame.append(UInt8(padLen))
            frame.append(payload)
            frame.append(contentsOf: padding)
            try await sendRaw(frame)
        } else {
            guard let key else { throw SSHTunnelError.closed }
            let blockSize = 16
            let unpadded = 1 + payload.count
            var padLen = blockSize - (unpadded % blockSize)
            if padLen < 4 { padLen += blockSize }
            var padding = [UInt8](repeating: 0, count: padLen)
            _ = SecRandomCopyBytes(kSecRandomDefault, padLen, &padding)

            let packetLen = UInt32(1 + payload.count + padLen)
            var aad = Data(capacity: 4)
            aad.appendBigEndian(packetLen)

            var plain = Data(capacity: Int(packetLen))
            plain.append(UInt8(padLen))
            plain.append(payload)
            plain.append(contentsOf: padding)

            let nonce = try AES.GCM.Nonce(data: iv)
            incrementNonce()
            let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce, authenticating: aad)

            var wire = Data(capacity: 4 + sealed.ciphertext.count + 16)
            wire.append(aad)
            wire.append(sealed.ciphertext)
            wire.append(sealed.tag)
            try await sendRaw(wire)
        }
    }

    private func incrementNonce() {
        for i in stride(from: 11, through: 4, by: -1) {
            let (next, overflow) = iv[i].addingReportingOverflow(1)
            iv[i] = next
            if !overflow { break }
        }
    }
}

/// Pure-Swift SSH-2 (`curve25519-sha256` + `aes256-gcm@openssh.com` + `ssh-ed25519`)
/// `direct-tcpip` port forwarder that exposes an ephemeral `127.0.0.1:<port>` loopback
/// endpoint for `RFBClientSession`.
public final class SSHTunnelForwarder: @unchecked Sendable {
    private struct StopResources: @unchecked Sendable {
        let task: Task<Void, Never>?
        let client: NWConnection?
        let listener: NWListener?
        let ssh: NWConnection?
    }

    private struct UncheckedBox<T>: @unchecked Sendable {
        let value: T
    }

    private struct LifecycleState: @unchecked Sendable {
        var sshConnection: NWConnection?
        var localListener: NWListener?
        var localClientConnection: NWConnection?
        var remoteChannelID: UInt32 = 0
        var remoteMaxPacket: Int = 28_000
        var pumpTask: Task<Void, Never>?
        var isStopped = false
        var localPort: UInt16 = 0
        var hostKeyFingerprint: String?
        var lastError: SSHTunnelError?
    }

    private struct InboundState {
        var receiveBuffer = Data()
        var receiveCursor = 0
        var isInboundEncrypted = false
        var s2cKey: SymmetricKey?
        var s2cIV = [UInt8](repeating: 0, count: 12)
        var sessionID = Data()
    }

    private let config: SSHTunnelConfiguration
    private let sshPassword: String?
    private let privateKey: Curve25519.Signing.PrivateKey

    private let ioQueue = DispatchQueue(label: "com.mesutcy.remotedesktop.ssh.io", qos: .userInteractive)
    private let outbound = SSHOutboundWriter()
    private let remoteWindow = SSHRemoteWindow()
    private let lifecycle = OSAllocatedUnfairLock(initialState: LifecycleState())
    private var inbound = InboundState()

    public var localPort: UInt16 {
        lifecycle.withLock { $0.localPort }
    }

    public var hostKeyFingerprint: String? {
        lifecycle.withLock { $0.hostKeyFingerprint }
    }

    public var lastError: SSHTunnelError? {
        lifecycle.withLock { $0.lastError }
    }

    public init(
        config: SSHTunnelConfiguration,
        sshPassword: String? = nil,
        privateKey: Curve25519.Signing.PrivateKey = SSHTunnelKeyStore.loadOrCreatePrivateKey()
    ) {
        self.config = config
        self.sshPassword = sshPassword
        self.privateKey = privateKey
    }

    deinit {
        stop()
    }

    /// Connects SSH, authenticates, opens `direct-tcpip` to the remote RFB port,
    /// and returns the local loopback port for `RFBClientSession` to connect to.
    public func start() async throws -> UInt16 {
        do {
            let host = config.sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty, let nwPort = NWEndpoint.Port(rawValue: config.sshPort) else {
                throw SSHTunnelError.invalidEndpoint("\(config.sshHost):\(config.sshPort)")
            }

            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 15
            let params = NWParameters(tls: nil, tcp: tcp)
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

            let stopped = lifecycle.withLock { state -> Bool in
                guard !state.isStopped else { return true }
                state.sshConnection = conn
                return false
            }
            if stopped {
                conn.cancel()
                throw SSHTunnelError.closed
            }

            await outbound.attach(conn)
            try await connectNW(conn, timeoutSeconds: 12)
            try await performSSHHandshakeAndAuth(host: host, port: config.sshPort)
            try await openDirectTCPIPChannel()
            let port = try await startLoopbackListener()
            lifecycle.withLock { $0.localPort = port }
            return port
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        let resources: StopResources? = lifecycle.withLock { state in
            guard !state.isStopped else { return nil }
            state.isStopped = true
            let task = state.pumpTask
            state.pumpTask = nil
            let client = state.localClientConnection
            state.localClientConnection = nil
            let listener = state.localListener
            state.localListener = nil
            let ssh = state.sshConnection
            state.sshConnection = nil
            return StopResources(task: task, client: client, listener: listener, ssh: ssh)
        }
        guard let resources else { return }
        remoteWindow.close()
        resources.task?.cancel()
        resources.client?.cancel()
        resources.listener?.cancel()
        resources.ssh?.cancel()
        let outboundWriter = self.outbound
        Task { await outboundWriter.detach() }
    }

    private func recordErrorAndStop(_ error: SSHTunnelError) {
        lifecycle.withLock {
            if $0.lastError == nil { $0.lastError = error }
        }
        stop()
    }

    // MARK: - SSH-2 Handshake & Authentication

    private func performSSHHandshakeAndAuth(host: String, port: UInt16) async throws {
        // 1. Version exchange
        let clientVersion = "SSH-2.0-VampControl_1.0"
        try await outbound.sendRaw(Data("\(clientVersion)\r\n".utf8))
        let serverVersion = try await readServerVersionBanner()
        guard serverVersion.hasPrefix("SSH-2.0-") else {
            throw SSHTunnelError.handshakeFailed("server banner \(serverVersion)")
        }

        // 2. KEXINIT
        let clientKexInit = buildKexInitPayload()
        try await outbound.sendPacket(clientKexInit)

        let serverKexInit = try await readPacket()
        guard serverKexInit.first == 20 else {
            throw SSHTunnelError.handshakeFailed("expected KEXINIT")
        }
        try validateServerKexInit(serverKexInit)

        // 3. Curve25519 ECDH Key Exchange (RFC 8731)
        let ephemeralPriv = Curve25519.KeyAgreement.PrivateKey()
        let clientPubRaw = ephemeralPriv.publicKey.rawRepresentation
        var kexInitMsg = Data([30]) // SSH_MSG_KEX_ECDH_INIT
        kexInitMsg.appendSSHString(clientPubRaw)
        try await outbound.sendPacket(kexInitMsg)

        let kexReply = try await readPacket()
        guard kexReply.first == 31 else {
            throw SSHTunnelError.handshakeFailed("expected KEX_ECDH_REPLY")
        }

        var reader = SSHBinaryReader(data: kexReply, offset: 1)
        guard let hostKeyBlob = reader.readStringData(),
              let serverPubRaw = reader.readStringData(),
              let signatureBlob = reader.readStringData() else {
            throw SSHTunnelError.handshakeFailed("malformed KEX_ECDH_REPLY")
        }

        let serverEphemeralPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPubRaw)
        let sharedSecret = try ephemeralPriv.sharedSecretFromKeyAgreement(with: serverEphemeralPub)
        let sharedRaw = sharedSecret.withUnsafeBytes { Data($0) }
        guard sharedRaw.contains(where: { $0 != 0 }) else {
            throw SSHTunnelError.handshakeFailed("invalid all-zero ECDH shared secret")
        }

        // Exchange hash H = SHA256(V_C || V_S || I_C || I_S || K_S || Q_C || Q_S || K)
        var hashInput = Data()
        hashInput.appendSSHString(clientVersion)
        hashInput.appendSSHString(serverVersion)
        hashInput.appendSSHString(clientKexInit)
        hashInput.appendSSHString(serverKexInit)
        hashInput.appendSSHString(hostKeyBlob)
        hashInput.appendSSHString(clientPubRaw)
        hashInput.appendSSHString(serverPubRaw)
        hashInput.appendSSHMPInt(sharedRaw)
        let exchangeHash = Data(SHA256.hash(data: hashInput))
        inbound.sessionID = exchangeHash

        // Verify server's Ed25519 signature over H BEFORE checking/saving any TOFU host key pin!
        try verifyHostSignatureIfEd25519(hostKeyBlob: hostKeyBlob, signatureBlob: signatureBlob, exchangeHash: exchangeHash)

        // Now check / TOFU-pin the cryptographically proven server host key fingerprint.
        let fingerprint = SSHTunnelKeyStore.sha256Fingerprint(ofKeyBlob: hostKeyBlob)
        lifecycle.withLock { $0.hostKeyFingerprint = fingerprint }
        if let pinned = SSHTunnelKeyStore.pinnedFingerprint(host: host, port: port) {
            if pinned != fingerprint {
                throw SSHTunnelError.hostKeyMismatch(expected: pinned, actual: fingerprint)
            }
        } else {
            SSHTunnelKeyStore.savePinnedFingerprint(fingerprint, host: host, port: port)
        }

        // Derive AES-256-GCM keys & 12-byte IVs (RFC 4253 §7.2 + RFC 5647)
        var kEncoded = Data()
        kEncoded.appendSSHMPInt(sharedRaw)

        let ivC2S = deriveKey(kEncoded: kEncoded, h: exchangeHash, letter: "A", length: 12)
        let ivS2C = deriveKey(kEncoded: kEncoded, h: exchangeHash, letter: "B", length: 12)
        let keyC2S = deriveKey(kEncoded: kEncoded, h: exchangeHash, letter: "C", length: 32)
        let keyS2C = deriveKey(kEncoded: kEncoded, h: exchangeHash, letter: "D", length: 32)

        // 4. NEWKEYS
        try await outbound.sendPacket(Data([21])) // SSH_MSG_NEWKEYS
        let serverNewKeys = try await readPacket()
        guard serverNewKeys.first == 21 else {
            throw SSHTunnelError.handshakeFailed("expected NEWKEYS")
        }

        await outbound.enableEncryption(key: SymmetricKey(data: keyC2S), iv: Array(ivC2S))
        inbound.s2cIV = Array(ivS2C)
        inbound.s2cKey = SymmetricKey(data: keyS2C)
        inbound.isInboundEncrypted = true

        // 5. Request ssh-userauth service
        var svcReq = Data([5]) // SSH_MSG_SERVICE_REQUEST
        svcReq.appendSSHString("ssh-userauth")
        try await outbound.sendPacket(svcReq)

        let svcResp = try await readNextNonIgnorePacket()
        guard svcResp.first == 6 else { // SSH_MSG_SERVICE_ACCEPT
            throw SSHTunnelError.handshakeFailed("ssh-userauth service rejected")
        }

        // 6. User authentication (Ed25519 publickey or password)
        let user = config.sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty else { throw SSHTunnelError.authenticationFailed }

        if config.usePublicKeyAuth {
            let pubBlob = SSHTunnelKeyStore.publicKeyBlob(for: privateKey.publicKey)
            var toSign = Data()
            toSign.appendSSHString(inbound.sessionID)
            toSign.append(50) // SSH_MSG_USERAUTH_REQUEST
            toSign.appendSSHString(user)
            toSign.appendSSHString("ssh-connection")
            toSign.appendSSHString("publickey")
            toSign.append(1) // has signature
            toSign.appendSSHString("ssh-ed25519")
            toSign.appendSSHString(pubBlob)

            let rawSig = try privateKey.signature(for: toSign)
            var sigBlob = Data()
            sigBlob.appendSSHString("ssh-ed25519")
            sigBlob.appendSSHString(rawSig)

            var authReq = Data([50])
            authReq.appendSSHString(user)
            authReq.appendSSHString("ssh-connection")
            authReq.appendSSHString("publickey")
            authReq.append(1)
            authReq.appendSSHString("ssh-ed25519")
            authReq.appendSSHString(pubBlob)
            authReq.appendSSHString(sigBlob)
            try await outbound.sendPacket(authReq)
        } else {
            guard let pw = sshPassword, !pw.isEmpty else {
                throw SSHTunnelError.authenticationFailed
            }
            var authReq = Data([50])
            authReq.appendSSHString(user)
            authReq.appendSSHString("ssh-connection")
            authReq.appendSSHString("password")
            authReq.append(0) // FALSE
            authReq.appendSSHString(pw)
            try await outbound.sendPacket(authReq)
        }

        while true {
            let resp = try await readNextNonIgnorePacket()
            guard let msgType = resp.first else { throw SSHTunnelError.closed }
            if msgType == 52 { // SSH_MSG_USERAUTH_SUCCESS
                break
            } else if msgType == 53 { // SSH_MSG_USERAUTH_BANNER
                continue
            } else if msgType == 20 { // SSH_MSG_KEXINIT
                throw SSHTunnelError.rekeyRequired
            } else {
                throw SSHTunnelError.authenticationFailed
            }
        }
    }

    private func validateServerKexInit(_ serverKexInit: Data) throws {
        // 1 byte msg type + 16 byte cookie, followed by 10 name-lists.
        guard serverKexInit.count > 17 else {
            throw SSHTunnelError.handshakeFailed("truncated server KEXINIT")
        }
        var r = SSHBinaryReader(data: serverKexInit, offset: 17)
        guard let kexList = r.readUTF8String()?.split(separator: ",").map(String.init),
              let hostKeyList = r.readUTF8String()?.split(separator: ",").map(String.init),
              let encC2S = r.readUTF8String()?.split(separator: ",").map(String.init),
              let encS2C = r.readUTF8String()?.split(separator: ",").map(String.init) else {
            throw SSHTunnelError.handshakeFailed("malformed server KEXINIT name-lists")
        }
        guard kexList.contains("curve25519-sha256") || kexList.contains("curve25519-sha256@libssh.org") else {
            throw SSHTunnelError.handshakeFailed("server does not support curve25519-sha256 key exchange")
        }
        guard hostKeyList.contains("ssh-ed25519") else {
            throw SSHTunnelError.handshakeFailed("server does not support ssh-ed25519 host keys")
        }
        guard encC2S.contains("aes256-gcm@openssh.com") && encS2C.contains("aes256-gcm@openssh.com") else {
            throw SSHTunnelError.handshakeFailed("server does not support aes256-gcm@openssh.com")
        }
    }

    private func openDirectTCPIPChannel() async throws {
        var openMsg = Data([90]) // SSH_MSG_CHANNEL_OPEN
        openMsg.appendSSHString("direct-tcpip")
        openMsg.appendBigEndian(UInt32(0))               // sender channel = 0
        openMsg.appendBigEndian(UInt32(2 * 1024 * 1024)) // initial window = 2 MiB
        openMsg.appendBigEndian(UInt32(32_768))          // max packet = 32 KiB
        openMsg.appendSSHString(config.remoteTargetHost)
        openMsg.appendBigEndian(UInt32(config.remoteTargetPort))
        openMsg.appendSSHString("127.0.0.1")             // originator IP
        openMsg.appendBigEndian(UInt32(0))               // originator port
        try await outbound.sendPacket(openMsg)

        while true {
            let resp = try await readNextNonIgnorePacket()
            guard let msgType = resp.first else { throw SSHTunnelError.closed }
            if msgType == 91 { // SSH_MSG_CHANNEL_OPEN_CONFIRMATION
                var r = SSHBinaryReader(data: resp, offset: 1)
                _ = r.readUInt32() // recipient channel
                guard let senderChan = r.readUInt32(),
                      let initialWindow = r.readUInt32(),
                      let maxPkt = r.readUInt32() else {
                    throw SSHTunnelError.channelOpenFailed("invalid confirmation")
                }
                let clampedMaxPkt = max(1024, min(Int(maxPkt), 28_000))
                lifecycle.withLock { state in
                    state.remoteChannelID = senderChan
                    state.remoteMaxPacket = clampedMaxPkt
                }
                remoteWindow.reset(initialWindow: initialWindow)
                return
            } else if msgType == 92 { // SSH_MSG_CHANNEL_OPEN_FAILURE
                var r = SSHBinaryReader(data: resp, offset: 1)
                _ = r.readUInt32()
                _ = r.readUInt32()
                let desc = r.readUTF8String() ?? "port forward denied"
                throw SSHTunnelError.channelOpenFailed(desc)
            } else if msgType == 20 { // SSH_MSG_KEXINIT
                throw SSHTunnelError.rekeyRequired
            } else if msgType == 80 { // SSH_MSG_GLOBAL_REQUEST (e.g. hostkeys-00@openssh.com)
                continue
            }
        }
    }

    // MARK: - Ephemeral Loopback Bridge

    private func startLoopbackListener() async throws -> UInt16 {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)

        let stopped = lifecycle.withLock { state -> Bool in
            guard !state.isStopped else { return true }
            state.localListener = listener
            return false
        }
        if stopped {
            listener.cancel()
            throw SSHTunnelError.closed
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
                let gate = SSHContinuationGate(cont)
                if Task.isCancelled {
                    listener.cancel()
                    gate.finish(.failure(CancellationError()))
                    return
                }

                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if let p = listener.port?.rawValue, p > 0 {
                            gate.finish(.success(p))
                        } else {
                            gate.finish(.failure(SSHTunnelError.listenerFailed("no ephemeral port assigned")))
                        }
                    case .failed(let err):
                        gate.finish(.failure(SSHTunnelError.listenerFailed(err.localizedDescription)))
                    case .cancelled:
                        gate.finish(.failure(SSHTunnelError.closed))
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { [weak self] clientConn in
                    guard let self else { clientConn.cancel(); return }
                    let accepted = self.lifecycle.withLock { state -> Bool in
                        // Accept only a single RFB client connection per tunnel.
                        guard !state.isStopped, state.localClientConnection == nil else {
                            return false
                        }
                        state.localClientConnection = clientConn
                        return true
                    }
                    guard accepted else {
                        clientConn.cancel()
                        return
                    }
                    clientConn.start(queue: self.ioQueue)
                    self.startBidirectionalPump(clientConn: clientConn)
                }

                listener.start(queue: ioQueue)
            }
        } onCancel: {
            listener.cancel()
        }
    }

    private func startBidirectionalPump(clientConn: NWConnection) {
        let (remoteChannelID, remoteMaxPacket) = lifecycle.withLock { ($0.remoteChannelID, $0.remoteMaxPacket) }
        let task = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                // Local RFB -> SSH channel (with remote window backpressure)
                group.addTask { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled {
                        do {
                            let chunk = try await self.receiveNWChunk(from: clientConn)
                            guard !chunk.isEmpty else { break }
                            var offset = 0
                            while offset < chunk.count && !Task.isCancelled {
                                let desired = min(remoteMaxPacket, chunk.count - offset)
                                let granted = try await self.remoteWindow.consume(upTo: desired)
                                let end = offset + granted
                                let slice = Data(chunk[offset..<end])
                                var msg = Data([94]) // SSH_MSG_CHANNEL_DATA
                                msg.appendBigEndian(remoteChannelID)
                                msg.appendSSHString(slice)
                                try await self.outbound.sendPacket(msg)
                                offset = end
                            }
                        } catch {
                            break
                        }
                    }
                    self.stop()
                }

                // SSH channel -> Local RFB
                group.addTask { [weak self] in
                    guard let self else { return }
                    var bytesSinceWindowAdjust: UInt32 = 0
                    while !Task.isCancelled {
                        do {
                            let packet = try await self.readNextNonIgnorePacket()
                            guard let msgType = packet.first else { break }
                            switch msgType {
                            case 20: // SSH_MSG_KEXINIT (server-initiated rekey)
                                sshLog.info("Server initiated SSH rekey (SSH_MSG_KEXINIT); closing tunnel cleanly for reconnect")
                                self.recordErrorAndStop(.rekeyRequired)
                                return
                            case 93: // SSH_MSG_CHANNEL_WINDOW_ADJUST
                                var r = SSHBinaryReader(data: packet, offset: 1)
                                _ = r.readUInt32() // recipient channel
                                if let delta = r.readUInt32(), delta > 0 {
                                    self.remoteWindow.add(delta)
                                }
                            case 94: // SSH_MSG_CHANNEL_DATA
                                var r = SSHBinaryReader(data: packet, offset: 1)
                                _ = r.readUInt32() // recipient channel
                                if let payload = r.readStringData(), !payload.isEmpty {
                                    try await self.sendNW(payload, on: clientConn)
                                    bytesSinceWindowAdjust &+= UInt32(payload.count)
                                    if bytesSinceWindowAdjust >= 512 * 1024 {
                                        var adj = Data([93]) // SSH_MSG_CHANNEL_WINDOW_ADJUST
                                        adj.appendBigEndian(remoteChannelID)
                                        adj.appendBigEndian(bytesSinceWindowAdjust)
                                        try await self.outbound.sendPacket(adj)
                                        bytesSinceWindowAdjust = 0
                                    }
                                }
                            case 96, 97: // CHANNEL_EOF / CHANNEL_CLOSE
                                self.stop()
                                return
                            default:
                                break
                            }
                        } catch {
                            break
                        }
                    }
                    self.stop()
                }
            }
        }
        let shouldCancel = lifecycle.withLock { state -> Bool in
            if state.isStopped { return true }
            state.pumpTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    // MARK: - SSH Packet Framing & Crypto

    private func buildKexInitPayload() -> Data {
        var payload = Data([20]) // SSH_MSG_KEXINIT
        var cookie = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &cookie)
        payload.append(contentsOf: cookie)
        payload.appendSSHString("curve25519-sha256,curve25519-sha256@libssh.org") // kex
        payload.appendSSHString("ssh-ed25519")                                   // host key
        payload.appendSSHString("aes256-gcm@openssh.com")                        // cipher c2s
        payload.appendSSHString("aes256-gcm@openssh.com")                        // cipher s2c
        payload.appendSSHString("none")                                          // mac c2s (AEAD)
        payload.appendSSHString("none")                                          // mac s2c (AEAD)
        payload.appendSSHString("none")                                          // compression c2s
        payload.appendSSHString("none")                                          // compression s2c
        payload.appendSSHString("")                                              // lang c2s
        payload.appendSSHString("")                                              // lang s2c
        payload.append(0)                                                        // first_kex_packet_follows
        payload.appendBigEndian(UInt32(0))                                       // reserved
        return payload
    }

    private func verifyHostSignatureIfEd25519(hostKeyBlob: Data, signatureBlob: Data, exchangeHash: Data) throws {
        var kr = SSHBinaryReader(data: hostKeyBlob)
        guard let keyAlgo = kr.readUTF8String(), keyAlgo == "ssh-ed25519",
              let rawPub = kr.readStringData() else {
            throw SSHTunnelError.handshakeFailed("unsupported server host key type")
        }
        var sr = SSHBinaryReader(data: signatureBlob)
        guard let sigAlgo = sr.readUTF8String(), sigAlgo == "ssh-ed25519",
              let rawSig = sr.readStringData() else {
            throw SSHTunnelError.handshakeFailed("malformed server signature")
        }
        let pub = try Curve25519.Signing.PublicKey(rawRepresentation: rawPub)
        guard pub.isValidSignature(rawSig, for: exchangeHash) else {
            throw SSHTunnelError.handshakeFailed("invalid SSH server host key signature")
        }
    }

    private func deriveKey(kEncoded: Data, h: Data, letter: Character, length: Int) -> Data {
        var result = Data()
        var seed = Data()
        seed.append(kEncoded)
        seed.append(h)
        seed.append(UInt8(letter.asciiValue!))
        seed.append(inbound.sessionID)
        var block = Data(SHA256.hash(data: seed))
        result.append(block)
        while result.count < length {
            var nextSeed = Data()
            nextSeed.append(kEncoded)
            nextSeed.append(h)
            nextSeed.append(result)
            block = Data(SHA256.hash(data: nextSeed))
            result.append(block)
        }
        return Data(result.prefix(length))
    }

    private func incrementGCMNonce(_ iv: inout [UInt8]) {
        // RFC 5647: bytes 4..11 are a 64-bit big-endian invocation counter.
        for i in stride(from: 11, through: 4, by: -1) {
            let (next, overflow) = iv[i].addingReportingOverflow(1)
            iv[i] = next
            if !overflow { break }
        }
    }

    private func readPacket() async throws -> Data {
        let lenBytes = try await readExact(4)
        let packetLen = Int(lenBytes.readUInt32BE(at: 0))
        guard packetLen >= 2 && packetLen <= 350_000 else {
            throw SSHTunnelError.handshakeFailed("invalid SSH packet length \(packetLen)")
        }

        if !inbound.isInboundEncrypted {
            let body = try await readExact(packetLen)
            let padLen = Int(body[0])
            let payloadLen = packetLen - 1 - padLen
            guard payloadLen >= 0 else { throw SSHTunnelError.handshakeFailed("invalid SSH padding") }
            return Data(body[1..<(1 + payloadLen)])
        } else {
            guard let key = inbound.s2cKey else { throw SSHTunnelError.closed }
            let cipherAndTag = try await readExact(packetLen + 16)
            let ciphertext = cipherAndTag.prefix(packetLen)
            let tag = cipherAndTag.suffix(16)
            let nonce = try AES.GCM.Nonce(data: inbound.s2cIV)
            incrementGCMNonce(&inbound.s2cIV)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plain = try AES.GCM.open(box, using: key, authenticating: lenBytes)
            let padLen = Int(plain[0])
            let payloadLen = plain.count - 1 - padLen
            guard payloadLen >= 0 else { throw SSHTunnelError.handshakeFailed("invalid encrypted SSH padding") }
            return Data(plain[1..<(1 + payloadLen)])
        }
    }

    private func readNextNonIgnorePacket() async throws -> Data {
        while true {
            let pkt = try await readPacket()
            guard let t = pkt.first else { throw SSHTunnelError.closed }
            if t == 2 || t == 4 { // SSH_MSG_IGNORE / SSH_MSG_DEBUG
                continue
            }
            if t == 1 { // SSH_MSG_DISCONNECT
                throw SSHTunnelError.closed
            }
            return pkt
        }
    }

    private func readServerVersionBanner() async throws -> String {
        for _ in 0..<20 {
            var line = Data()
            while line.count < 255 {
                let b = try await readExact(1)[0]
                if b == 0x0A { break }
                if b != 0x0D { line.append(b) }
            }
            if let str = String(data: line, encoding: .utf8), str.hasPrefix("SSH-") {
                return str
            }
        }
        throw SSHTunnelError.handshakeFailed("missing SSH server banner")
    }

    // MARK: - Network.framework Helpers

    private static func readableSSHError(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return "Connection refused on SSH port. Make sure Remote Login is turned on in macOS System Settings → General → Sharing → Remote Login."
            case .EHOSTUNREACH, .ENETUNREACH:
                return "No route to the SSH host. Check Wi-Fi or Tailscale and try again."
            case .ETIMEDOUT:
                return "SSH connection timed out. Verify your Mac is awake and reachable."
            default:
                return error.localizedDescription
            }
        case .dns:
            return "Could not resolve the SSH hostname. Check the address or try an IP."
        default:
            return error.localizedDescription
        }
    }

    private func connectNW(_ conn: NWConnection, timeoutSeconds: Double) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let gate = SSHContinuationGate(cont)
                if Task.isCancelled {
                    conn.cancel()
                    gate.finish(.failure(CancellationError()))
                    return
                }
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        gate.finish(.success(()))
                    case .failed(let e):
                        gate.finish(.failure(SSHTunnelError.connectionFailed(Self.readableSSHError(e))))
                    case .cancelled:
                        gate.finish(.failure(SSHTunnelError.closed))
                    case .waiting(let e):
                        if case .posix(let code) = e, code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH {
                            gate.finish(.failure(SSHTunnelError.connectionFailed(Self.readableSSHError(e))))
                        }
                    default:
                        break
                    }
                }
                conn.start(queue: ioQueue)
                ioQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
                    gate.finish(.failure(SSHTunnelError.connectionFailed("connection timed out")))
                }
            }
        } onCancel: {
            conn.cancel()
        }
        conn.stateUpdateHandler = nil
    }

    private func sendNW(_ data: Data, on conn: NWConnection) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let gate = SSHContinuationGate(cont)
                if Task.isCancelled {
                    gate.finish(.failure(CancellationError()))
                    return
                }
                conn.send(content: data, completion: .contentProcessed { err in
                    if let err {
                        gate.finish(.failure(SSHTunnelError.connectionFailed(err.localizedDescription)))
                    } else {
                        gate.finish(.success(()))
                    }
                })
            }
        } onCancel: {
            conn.cancel()
        }
    }

    private func readExact(_ count: Int) async throws -> Data {
        guard let conn = lifecycle.withLock({ UncheckedBox(value: $0.sshConnection) }).value else {
            throw SSHTunnelError.closed
        }
        while inbound.receiveBuffer.count - inbound.receiveCursor < count {
            if inbound.receiveCursor > 65_536 {
                inbound.receiveBuffer = Data(inbound.receiveBuffer[inbound.receiveCursor...])
                inbound.receiveCursor = 0
            }
            let chunk = try await receiveNWChunk(from: conn)
            guard !chunk.isEmpty else { throw SSHTunnelError.closed }
            inbound.receiveBuffer.append(chunk)
        }
        let start = inbound.receiveCursor
        let slice = Data(inbound.receiveBuffer[start..<(start + count)])
        inbound.receiveCursor += count
        if inbound.receiveCursor == inbound.receiveBuffer.count {
            inbound.receiveBuffer.removeAll(keepingCapacity: true)
            inbound.receiveCursor = 0
        }
        return slice
    }

    private func receiveNWChunk(from conn: NWConnection) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                let gate = SSHContinuationGate(cont)
                if Task.isCancelled {
                    gate.finish(.failure(CancellationError()))
                    return
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let error {
                        gate.finish(.failure(SSHTunnelError.connectionFailed(error.localizedDescription)))
                    } else if let data, !data.isEmpty {
                        gate.finish(.success(data))
                    } else if isComplete {
                        gate.finish(.failure(SSHTunnelError.closed))
                    } else {
                        gate.finish(.failure(SSHTunnelError.closed))
                    }
                }
            }
        } onCancel: {
            conn.cancel()
        }
    }
}
