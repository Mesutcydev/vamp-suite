import SwiftUI
import SharedModels

#if canImport(DeclaredAgeRange)
import DeclaredAgeRange
#endif

/// High-level presentation and interaction-blocking state of the Declared Age Range gate.
/// Enables iOS apps to present a dedicated `UIWindow` shield above covers/sheets and
/// macOS/Sync hosts to block menu-bar and Settings actions while pending or blocked.
public enum DeclaredAgeRangeGatePresentationState: Equatable, Sendable {
    /// Non-store build or initial check completed with `.allowed`.
    case allowed
    /// Store build whose initial age-range check has not yet completed.
    case pendingInitialCheck
    /// User is confirmed under the required minimum age.
    case blocked(minimumAge: Int)

    /// True while sensitive UI, menu-bar actions, Settings, or connections should be gated.
    public var isBlockingInteraction: Bool {
        switch self {
        case .allowed:
            return false
        case .pendingInitialCheck, .blocked:
            return true
        }
    }

    /// True only when the user is confirmed under the minimum age and must see the opaque shield.
    public var isBlockedUnderMinimumAge: Bool {
        if case .blocked = self { return true }
        return false
    }
}

/// Observable state machine holding the in-memory result of the Declared Age Range check.
///
/// Raw age bounds are intentionally never persisted to disk, logged, or sent over the network
/// (California AB 1043 data minimization and App Store "Data Not Collected" compliance).
@MainActor
public final class DeclaredAgeRangeGateModel: ObservableObject {
    @Published public private(set) var evaluation: AgeAssuranceEvaluation = .allowed
    @Published public private(set) var isChecking = false
    @Published public private(set) var hasCompletedInitialCheck = false
    /// True when the active distribution requires an initial regulatory check before allowing
    /// unrestricted access. Remains true while checking or after cancellation until a check finishes.
    @Published public private(set) var requiresBlockingCheck: Bool
    /// Monotonic counter incremented when an external shield (e.g. a dedicated iOS `UIWindow`
    /// or macOS menu-bar action) requests a manual retry.
    @Published public private(set) var retryRequestCount = 0

    /// Optional callback notified whenever `presentationState` changes so iOS can manage a
    /// dedicated `UIWindow` shield above covers/sheets and macOS/Sync can update menu-bar/Settings gates.
    public var onGateStateChanged: (@MainActor (DeclaredAgeRangeGatePresentationState) -> Void)?

    public var isBlocked: Bool { evaluation.isBlocked }

    /// True when a blocking regulatory check is required and has not yet completed.
    public var isPendingInitialCheck: Bool {
        requiresBlockingCheck && !hasCompletedInitialCheck
    }

    /// Unified presentation state combining pending initial check and blocked status.
    public var presentationState: DeclaredAgeRangeGatePresentationState {
        if case .blockedUnderMinimumAge(let minimumAge) = evaluation {
            return .blocked(minimumAge: minimumAge)
        }
        if isPendingInitialCheck {
            return .pendingInitialCheck
        }
        return .allowed
    }

    /// True when either the initial blocking check is still pending or the user is blocked.
    public var isGateActive: Bool {
        presentationState.isBlockingInteraction
    }

    public init(isStoreDistribution: Bool = VampProductIdentity.isStoreDistribution) {
        self.requiresBlockingCheck = isStoreDistribution
    }

    /// Triggers a manual re-evaluation (e.g. from a dedicated `UIWindow` shield's "Check Again" button).
    public func requestRetry() {
        retryRequestCount += 1
    }

    /// Allows host/client surfaces to explicitly reflect whether a blocking check is required
    /// (for example after querying `DeclaredAgeRangeAvailability.requiresRegulatoryCheck()`).
    public func setRequiresBlockingCheck(_ required: Bool) {
        let previous = presentationState
        requiresBlockingCheck = required
        if !required, !evaluation.isBlocked {
            evaluation = .allowed
        }
        notifyIfPresentationStateChanged(from: previous)
    }

    /// Runs the age check once per app lifecycle unless `force` is `true` (e.g. "Check Again").
    ///
    /// Cancellation safety: if `fetcher` throws `CancellationError` (or the surrounding `Task`
    /// is cancelled before completion), this method does NOT overwrite `evaluation` to `.allowed`
    /// and does NOT set `hasCompletedInitialCheck = true`. Throwing callers receive the error
    /// unmodified so cancelled lifecycle tasks leave the check pending for retry.
    public func performCheck(
        force: Bool = false,
        isStoreDistribution: Bool = VampProductIdentity.isStoreDistribution,
        fetcher: @MainActor () async throws -> AgeAssuranceEvaluation
    ) async rethrows {
        let previousState = presentationState
        guard isStoreDistribution else {
            requiresBlockingCheck = false
            evaluation = .allowed
            notifyIfPresentationStateChanged(from: previousState)
            return
        }

        requiresBlockingCheck = true
        notifyIfPresentationStateChanged(from: previousState)

        if !force && hasCompletedInitialCheck {
            return
        }
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        let result = try await fetcher()
        // Never treat a cooperatively cancelled check as a completed `.allowed` result.
        guard !Task.isCancelled else { return }

        let stateBeforeCommit = presentationState
        evaluation = result
        hasCompletedInitialCheck = true
        notifyIfPresentationStateChanged(from: stateBeforeCommit)
    }

    private func notifyIfPresentationStateChanged(from previous: DeclaredAgeRangeGatePresentationState) {
        let current = presentationState
        if current != previous {
            onGateStateChanged?(current)
        }
    }
}

/// Lightweight availability check for menu-bar hosts (e.g. Vamp Sync) that decide whether
/// to surface their popover window on launch so the system age-range sheet can anchor properly.
public enum DeclaredAgeRangeAvailability {
    public static func requiresRegulatoryCheck() async -> Bool {
        #if canImport(DeclaredAgeRange)
        guard VampProductIdentity.isStoreDistribution else { return false }
        if #available(iOS 26.4, macOS 26.4, *) {
            do {
                let features = try await AgeRangeService.shared.requiredRegulatoryFeatures
                return features.contains(.declaredAgeRangeRequired)
            } catch {
                return false
            }
        }
        return false
        #else
        return false
        #endif
    }
}

/// Opaque full-surface gate displayed when the OS reports the user is under the minimum age (13).
public struct VampAgeGateBlockedView: View {
    public let appName: String
    public let minimumAge: Int
    public let isChecking: Bool
    public let onRetry: () -> Void

    public init(
        appName: String,
        minimumAge: Int,
        isChecking: Bool,
        onRetry: @escaping () -> Void
    ) {
        self.appName = appName
        self.minimumAge = minimumAge
        self.isChecking = isChecking
        self.onRetry = onRetry
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("Age Requirement Not Met")
                .font(.headline)
                .multilineTextAlignment(.center)

            Text("\(appName) requires users to be at least \(minimumAge) years old. If your Apple Account age settings were updated, you can check again.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)

            Button {
                onRetry()
            } label: {
                if isChecking {
                    ProgressView()
                        .controlSize(.small)
                        .frame(minWidth: 96)
                } else {
                    Text("Check Again")
                        .frame(minWidth: 96)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isChecking)
            .padding(.top, 4)

            Link("Privacy Policy", destination: VampProductLinks.privacy)
                .font(.footnote)
                .padding(.top, 2)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundSurface)
        .contentShape(Rectangle())
        .allowsHitTesting(true)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder
    private var backgroundSurface: some View {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }
}

public extension View {
    /// Applies Apple's Declared Age Range check (California AB 1043) and blocks under-13 users
    /// behind an opaque overlay (or notifies `onGateStateChanged` so iOS can present a dedicated
    /// `UIWindow` shield above covers/sheets and macOS/Sync can block menu-bar/Settings actions).
    /// Completely inert on non-store (website/sideload) builds and on OS versions prior to
    /// iOS 26.2 / macOS 26.4.
    @ViewBuilder
    func vampDeclaredAgeRangeGate(
        model: DeclaredAgeRangeGateModel,
        appName: String,
        isReady: Bool = true,
        showsInlineOverlay: Bool = true,
        onBlocked: (@MainActor () async -> Void)? = nil,
        onGateStateChanged: (@MainActor (DeclaredAgeRangeGatePresentationState) -> Void)? = nil
    ) -> some View {
        #if canImport(DeclaredAgeRange)
        if VampProductIdentity.isStoreDistribution {
            if #available(iOS 26.2, macOS 26.4, *) {
                modifier(
                    DeclaredAgeRangePromptModifier(
                        model: model,
                        appName: appName,
                        isReady: isReady,
                        showsInlineOverlay: showsInlineOverlay,
                        onBlocked: onBlocked,
                        onGateStateChanged: onGateStateChanged
                    )
                )
            } else {
                self
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if canImport(DeclaredAgeRange)
@available(iOS 26.2, macOS 26.4, *)
private struct DeclaredAgeRangePromptModifier: ViewModifier {
    @ObservedObject var model: DeclaredAgeRangeGateModel
    let appName: String
    let isReady: Bool
    let showsInlineOverlay: Bool
    let onBlocked: (@MainActor () async -> Void)?
    let onGateStateChanged: (@MainActor (DeclaredAgeRangeGatePresentationState) -> Void)?

    @Environment(\.requestAgeRange) private var requestAgeRange
    @State private var retryCounter = 0

    private struct TriggerID: Equatable {
        let isReady: Bool
        let retryCounter: Int
        let externalRetryCounter: Int
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if showsInlineOverlay,
                   case .blockedUnderMinimumAge(let minimumAge) = model.evaluation {
                    VampAgeGateBlockedView(
                        appName: appName,
                        minimumAge: minimumAge,
                        isChecking: model.isChecking,
                        onRetry: { retryCounter += 1 }
                    )
                    .transition(.opacity)
                }
            }
            .onAppear {
                onGateStateChanged?(model.presentationState)
            }
            .task(
                id: TriggerID(
                    isReady: isReady,
                    retryCounter: retryCounter,
                    externalRetryCounter: model.retryRequestCount
                )
            ) {
                guard isReady else { return }
                let isManualRetry = retryCounter > 0 || model.retryRequestCount > 0
                do {
                    try await model.performCheck(force: isManualRetry) {
                        try await fetchEvaluation(isManualRetry: isManualRetry)
                    }
                } catch is CancellationError {
                    // Preserve pending state so the next active lifecycle retries the check.
                } catch {
                    // Unexpected error leaves initial check incomplete rather than bypassing.
                }
            }
            .onChange(of: model.presentationState) { _, newState in
                onGateStateChanged?(newState)
                if newState.isBlockedUnderMinimumAge {
                    Task { @MainActor in
                        await onBlocked?()
                    }
                }
            }
    }

    @MainActor
    private func fetchEvaluation(isManualRetry: Bool) async throws -> AgeAssuranceEvaluation {
        do {
            try Task.checkCancellation()
            if !isManualRetry {
                var requiredDeclaredAgeRange = false
                var isEligibleForAgeFeatures = false

                #if os(macOS)
                let features = try await AgeRangeService.shared.requiredRegulatoryFeatures
                requiredDeclaredAgeRange = features.contains(.declaredAgeRangeRequired)
                #else
                if #available(iOS 26.4, *) {
                    let features = try await AgeRangeService.shared.requiredRegulatoryFeatures
                    requiredDeclaredAgeRange = features.contains(.declaredAgeRangeRequired)
                } else {
                    isEligibleForAgeFeatures = try await AgeRangeService.shared.isEligibleForAgeFeatures
                }
                #endif

                try Task.checkCancellation()

                guard AgeAssurancePolicy.shouldRequestAgeRange(
                    isStoreDistribution: VampProductIdentity.isStoreDistribution,
                    requiredDeclaredAgeRange: requiredDeclaredAgeRange,
                    isEligibleForAgeFeatures: isEligibleForAgeFeatures
                ) else {
                    return .allowed
                }
            }

            let gates = AgeAssurancePolicy.statutoryAgeGates
            let response = try await requestAgeRange(ageGates: gates.0, gates.1, gates.2)
            try Task.checkCancellation()
            switch response {
            case .sharing(let range):
                return AgeAssurancePolicy.evaluate(
                    lowerBound: range.lowerBound,
                    upperBound: range.upperBound
                )
            case .declinedSharing:
                return AgeAssurancePolicy.evaluateDeclinedSharing()
            @unknown default:
                return .allowed
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            // Never break app functionality on unavailable service, older accounts,
            // network failures, declined onboarding, or unsigned local dev builds.
            return .allowed
        }
    }
}
#endif
