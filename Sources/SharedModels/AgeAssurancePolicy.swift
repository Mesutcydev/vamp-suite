import Foundation

/// Outcome of evaluating a user's age range against the app's minimum-age requirement.
public enum AgeAssuranceEvaluation: Sendable, Equatable {
    /// Access is permitted (meets minimum age, sharing was declined, or age data is unavailable).
    case allowed
    /// User is confirmed to be under the required minimum age.
    case blockedUnderMinimumAge(minimumAge: Int)

    public var isBlocked: Bool {
        if case .blockedUnderMinimumAge = self { return true }
        return false
    }
}

/// Pure, privacy-preserving policy for evaluating Declared Age Range signals
/// (e.g., California AB 1043 brackets: under 13, 13–15, 16–17, 18+).
///
/// Returned bounds are evaluated strictly in memory and must never be persisted,
/// logged, or transmitted to third parties.
public enum AgeAssurancePolicy: Sendable {
    public static let minimumAllowedAge = 13

    /// Statutory California AB 1043 age gates mapping to `<13`, `13–15`, `16–17`, and `18+`.
    public static let statutoryAgeGates: (Int, Int, Int) = (13, 16, 18)

    /// Evaluates optional inclusive age bounds returned by Apple's Declared Age Range API.
    ///
    /// - Note: When `ageGates` starts at `13`, Apple sets `lowerBound == nil` strictly for
    ///   users below the lowest threshold (reporting `upperBound` as `12` inclusive or `13`
    ///   as the threshold boundary depending on platform representation). Both are blocked.
    ///   Empty `(nil, nil)` or unexpected `upperBound > minimumAge` responses fail open so
    ///   unknown system states never falsely lock out eligible users.
    public static func evaluate(
        lowerBound: Int?,
        upperBound: Int?,
        minimumAge: Int = minimumAllowedAge
    ) -> AgeAssuranceEvaluation {
        if let lowerBound {
            if lowerBound >= minimumAge {
                return .allowed
            }
            if let upperBound, upperBound < minimumAge {
                return .blockedUnderMinimumAge(minimumAge: minimumAge)
            }
            return .allowed
        }

        if let upperBound, upperBound <= minimumAge {
            return .blockedUnderMinimumAge(minimumAge: minimumAge)
        }

        return .allowed
    }

    /// Declining to share an age range never falsely blocks access for existing or
    /// non-sharing accounts.
    public static func evaluateDeclinedSharing() -> AgeAssuranceEvaluation {
        .allowed
    }

    /// Determines whether the app should query the OS Declared Age Range API.
    /// Always returns `false` for non-store (website/sideload) builds.
    public static func shouldRequestAgeRange(
        isStoreDistribution: Bool,
        requiredDeclaredAgeRange: Bool,
        isEligibleForAgeFeatures: Bool
    ) -> Bool {
        isStoreDistribution && (requiredDeclaredAgeRange || isEligibleForAgeFeatures)
    }
}
