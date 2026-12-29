import Foundation
import SharedModels

public enum RemoteDesktopConstants {
    /// Sent in every signed signaling message, so each side can tell which app is older.
    /// Raise it when a signed message changes shape, and send the new fields only to a peer
    /// whose version is at least that: a peer re-encodes what it decoded to check the
    /// signature, so a field it does not know makes it reject the whole message.
    /// 1: everything before Vamp Sync 4.0.12. 2: `SessionReadyMessage` carries the session mode
    /// and Remote Unlock support.
    public static let protocolVersion = 2
    public static let bonjourServiceType = "_screenharbor._tcp."
    public static let defaultSignalingPort: UInt16 = 9471
    public static let defaultDataPort: UInt16 = 9472
    public static let defaultTLSSignalingPort: UInt16 = 9473
    public static let eventLogLimit = 500

    // Timeouts
    public static let signalingConnectTimeout: TimeInterval = 10
    public static let manualSignalingConnectTimeout: TimeInterval = 30
    public static let negotiationTimeout: TimeInterval = 65  // Must exceed trustPromptTimeout so host can approve
    /// Negotiation ceiling for AUTOMATIC reconnects to an already-trusted host (no fresh
    /// trust prompt expected). Much shorter than `negotiationTimeout` so a stalled candidate
    /// advances the sweep quickly instead of freezing a reconnect for up to a minute.
    public static let reconnectNegotiationTimeout: TimeInterval = 15
    public static let trustPromptTimeout: TimeInterval = 60
    public static let reconnectMaxAttempts = 5

    // Streaming
    public static let targetFrameRate = 30
    public static let maxBitrateKbps = 8000
    public static let stallDetectionInterval: TimeInterval = 3
    public static let heartbeatInterval: TimeInterval = 5

    /// A host fingerprint is advertised as a lowercase SHA-256 hex digest. Keep this
    /// validation in the shared layer so listener startup and Bonjour metadata cannot
    /// disagree about whether TLS is available.
    public static func isValidPublicKeyFingerprint(_ value: String) -> Bool {
        PublicKeyFingerprint.isValid(value)
    }
}

public enum RemoteDesktopError: Error, LocalizedError {
    case timeout(String)
    case connectionFailed(String)
    case signalingFailed(String)
    case negotiationFailed(String)
    case pipelineFailed(String)

    public var errorDescription: String? {
        switch self {
        case .timeout(let ctx): return "Timeout: \(ctx)"
        case .connectionFailed(let ctx): return "Connection failed: \(ctx)"
        case .signalingFailed(let ctx): return "Signaling failed: \(ctx)"
        case .negotiationFailed(let ctx): return "Negotiation failed: \(ctx)"
        case .pipelineFailed(let ctx): return "Pipeline failed: \(ctx)"
        }
    }
}

/// Gives up after `seconds` even when the operation ignores cancellation, as many system calls do.
/// A task group would still wait for such a call before returning.
public func withTimeout<T: Sendable>(
    seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let (results, continuation) = AsyncThrowingStream<T, Error>.makeStream()
    let work = Task {
        do {
            continuation.yield(try await operation())
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
    let limit = Task {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        continuation.finish(throwing: RemoteDesktopError.timeout("Operation timed out after \(Int(seconds))s"))
    }
    defer {
        work.cancel()
        limit.cancel()
    }
    for try await result in results { return result }
    throw CancellationError()
}
