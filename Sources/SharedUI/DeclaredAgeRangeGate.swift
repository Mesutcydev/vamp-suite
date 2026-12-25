import SwiftUI
import SharedModels

#if canImport(DeclaredAgeRange)
import DeclaredAgeRange
#endif

/// Observable state machine holding the in-memory result of the Declared Age Range check.
///
/// Raw age bounds are intentionally never persisted to disk, logged, or sent over the network
/// (California AB 1043 data minimization and App Store "Data Not Collected" compliance).
@MainActor
public final class DeclaredAgeRangeGateModel: ObservableObject {
    @Published public private(set) var evaluation: AgeAssuranceEvaluation = .allowed
    @Published public private(set) var isChecking = false

    public var isBlocked: Bool { evaluation.isBlocked }

    @Published public private(set) var hasCompletedInitialCheck = false

    public init() {}

    /// Runs the age check once per app lifecycle unless `force` is `true` (e.g. "Check Again").
    public func performCheck(
        force: Bool = false,
        isStoreDistribution: Bool = VampProductIdentity.isStoreDistribution,
        fetcher: @escaping @MainActor () async -> AgeAssuranceEvaluation
    ) async {
        guard isStoreDistribution else {
            evaluation = .allowed
            return
        }
        if !force && hasCompletedInitialCheck {
            return
        }
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        let result = await fetcher()
        evaluation = result
        hasCompletedInitialCheck = true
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
    /// behind an opaque overlay. Completely inert on non-store (website/sideload) builds and
    /// on OS versions prior to iOS 26.2 / macOS 26.4.
    @ViewBuilder
    func vampDeclaredAgeRangeGate(
        model: DeclaredAgeRangeGateModel,
        appName: String,
        isReady: Bool = true,
        onBlocked: (@MainActor () async -> Void)? = nil
    ) -> some View {
        #if canImport(DeclaredAgeRange)
        if VampProductIdentity.isStoreDistribution {
            if #available(iOS 26.2, macOS 26.4, *) {
                modifier(
                    DeclaredAgeRangePromptModifier(
                        model: model,
                        appName: appName,
                        isReady: isReady,
                        onBlocked: onBlocked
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
    let onBlocked: (@MainActor () async -> Void)?

    @Environment(\.requestAgeRange) private var requestAgeRange
    @State private var retryCounter = 0

    private struct TriggerID: Equatable {
        let isReady: Bool
        let retryCounter: Int
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if case .blockedUnderMinimumAge(let minimumAge) = model.evaluation {
                    VampAgeGateBlockedView(
                        appName: appName,
                        minimumAge: minimumAge,
                        isChecking: model.isChecking,
                        onRetry: { retryCounter += 1 }
                    )
                    .transition(.opacity)
                }
            }
            .task(id: TriggerID(isReady: isReady, retryCounter: retryCounter)) {
                guard isReady else { return }
                let isManualRetry = retryCounter > 0
                await model.performCheck(force: isManualRetry) {
                    await fetchEvaluation(isManualRetry: isManualRetry)
                }
            }
            .onChange(of: model.evaluation) { _, newValue in
                if newValue.isBlocked {
                    Task { @MainActor in
                        await onBlocked?()
                    }
                }
            }
    }

    @MainActor
    private func fetchEvaluation(isManualRetry: Bool) async -> AgeAssuranceEvaluation {
        do {
            if !isManualRetry {
                var requiredDeclaredAgeRange = false
                var isEligibleForAgeFeatures = false

                if #available(iOS 26.4, macOS 26.4, *) {
                    let features = try await AgeRangeService.shared.requiredRegulatoryFeatures
                    requiredDeclaredAgeRange = features.contains(.declaredAgeRangeRequired)
                } else {
                    isEligibleForAgeFeatures = try await AgeRangeService.shared.isEligibleForAgeFeatures
                }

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
        } catch {
            // Never break app functionality on unavailable service, older accounts,
            // network failures, declined onboarding, or unsigned local dev builds.
            return .allowed
        }
    }
}
#endif
