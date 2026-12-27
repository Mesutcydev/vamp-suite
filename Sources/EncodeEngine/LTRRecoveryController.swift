import Foundation

/// Bounded decision logic for the host's long-term-reference (LTR) loss-feedback loop.
///
/// The host samples the client-reported downlink loss (per-mille, from the periodic
/// ping) while streaming. This controller turns that stream into at most **one**
/// recovery action (`recover`) per ``Configuration/minimumRecoveryInterval`` when
/// loss crosses the absolute threshold or rises sharply between fresh samples, and
/// emits exactly one `recovered` transition once loss has stayed low long enough.
///
/// It is a pure value type with an injected `now` so the rate limit and trigger
/// windows can be unit-tested deterministically. The host only acts on `recover`
/// (invalidate LTR references + force an IDR); it must never force a keyframe on
/// every lossy sample, which is what this type prevents.
public struct LTRRecoveryController: Sendable {

    // MARK: - Configuration

    public struct Configuration: Sendable, Equatable {
        /// Loss at or above this level (per-mille, 0–1000) attempts a recovery.
        /// 50‰ = 5%, matching the adaptive bitrate controller's "lossy" onset.
        public var triggerLossPermille: Int
        /// A rise of at least this many per-mille over the previous fresh sample
        /// attempts a recovery even if the absolute level stays below `triggerLossPermille`.
        public var sharpRisePermille: Int
        /// Maximum age of the previous sample for a rise to count as "sharp".
        public var sharpRiseWindowSeconds: TimeInterval
        /// Loss at or below this level counts as recovered.
        public var recoveredLossPermille: Int
        /// How long loss must stay at/below `recoveredLossPermille` before the
        /// recovery state clears (avoids flapping on a single clean sample).
        public var recoveredHoldSeconds: TimeInterval
        /// Minimum spacing between forced recoveries. Also shared with
        /// client-requested keyframes via ``registerRecovery(at:)``.
        public var minimumRecoveryInterval: TimeInterval

        public init(
            triggerLossPermille: Int = 50,
            sharpRisePermille: Int = 40,
            sharpRiseWindowSeconds: TimeInterval = 2.0,
            recoveredLossPermille: Int = 15,
            recoveredHoldSeconds: TimeInterval = 2.0,
            minimumRecoveryInterval: TimeInterval = 1.0
        ) {
            self.triggerLossPermille = max(1, triggerLossPermille)
            self.sharpRisePermille = max(1, sharpRisePermille)
            self.sharpRiseWindowSeconds = max(0, sharpRiseWindowSeconds)
            self.recoveredLossPermille = max(0, recoveredLossPermille)
            self.recoveredHoldSeconds = max(0, recoveredHoldSeconds)
            self.minimumRecoveryInterval = max(0, minimumRecoveryInterval)
        }
    }

    public enum Reason: String, Sendable, Equatable {
        /// Loss crossed the absolute trigger threshold.
        case highLoss
        /// Loss jumped sharply relative to the previous fresh sample.
        case sharpRise
    }

    public enum Action: Equatable, Sendable {
        /// Nothing to do for this sample.
        case none
        /// Invalidate stale LTR references and force one fresh IDR.
        case recover(Reason)
        /// Loss has settled; recovery state was cleared.
        case recovered
    }

    // MARK: - State

    public let configuration: Configuration
    /// `true` from the first `recover` until loss has settled for the hold window.
    public private(set) var isRecovering = false
    /// Number of recovery actions emitted since init/`reset()`.
    public private(set) var recoveryCount = 0
    /// Timestamp of the most recent forced recovery (loss-driven or external).
    public private(set) var lastRecoveryAt: TimeInterval = -.infinity

    private var previousLossPermille: Int?
    private var previousSampleAt: TimeInterval?
    private var recoveredSince: TimeInterval?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: - Lifecycle

    /// Clear all per-session state. Call when a session starts, stops or tears down.
    public mutating func reset() {
        isRecovering = false
        recoveryCount = 0
        lastRecoveryAt = -.infinity
        previousLossPermille = nil
        previousSampleAt = nil
        recoveredSince = nil
    }

    /// Record a keyframe that was forced for a non-loss reason (client repair
    /// request, display switch, quality change) so this controller shares the
    /// same minimum-spacing budget instead of stacking a second IDR.
    public mutating func registerRecovery(at now: TimeInterval) {
        lastRecoveryAt = max(lastRecoveryAt, now)
    }

    // MARK: - Observation

    /// Feed one client loss sample (per-mille) and get the bounded action.
    ///
    /// Triggering is evaluated before the baseline advances, so a sharp rise is
    /// measured against the previous *fresh* sample. A `recover` is only returned
    /// when `now - lastRecoveryAt >= minimumRecoveryInterval`; while rate-limited
    /// the link stays in recovery state and the hold timer keeps resetting.
    public mutating func observe(lossPermille rawLoss: Int, now: TimeInterval) -> Action {
        let loss = max(0, min(1000, rawLoss))
        let previous = previousLossPermille
        let previousAt = previousSampleAt

        let highLoss = loss >= configuration.triggerLossPermille
        let previousIsFresh = previousAt.map {
            now >= $0 && now - $0 <= configuration.sharpRiseWindowSeconds
        } ?? false
        let sharpRise = previousIsFresh && previous.map {
            loss - $0 >= configuration.sharpRisePermille
        } ?? false

        previousLossPermille = loss
        previousSampleAt = now

        if highLoss || sharpRise {
            if now - lastRecoveryAt >= configuration.minimumRecoveryInterval {
                lastRecoveryAt = now
                isRecovering = true
                recoveredSince = nil
                recoveryCount += 1
                return .recover(highLoss ? .highLoss : .sharpRise)
            }
            // Rate-limited: a recovery was just forced. Keep the hold timer
            // cleared because the link is still lossy.
            if isRecovering { recoveredSince = nil }
            return .none
        }

        guard isRecovering else { return .none }

        if loss <= configuration.recoveredLossPermille {
            if let since = recoveredSince {
                if now - since >= configuration.recoveredHoldSeconds {
                    isRecovering = false
                    recoveredSince = nil
                    return .recovered
                }
            } else {
                recoveredSince = now
            }
        } else {
            recoveredSince = nil
        }
        return .none
    }
}
