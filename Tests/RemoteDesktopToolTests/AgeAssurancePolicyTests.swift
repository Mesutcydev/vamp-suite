import XCTest
@testable import SharedModels
@testable import SharedUI

final class AgeAssurancePolicyTests: XCTestCase {
    func testEvaluateBlocksUnderThirteenRepresentations() {
        XCTAssertEqual(
            AgeAssurancePolicy.evaluate(lowerBound: nil, upperBound: 12),
            .blockedUnderMinimumAge(minimumAge: 13)
        )
        XCTAssertEqual(
            AgeAssurancePolicy.evaluate(lowerBound: nil, upperBound: 13),
            .blockedUnderMinimumAge(minimumAge: 13)
        )
        XCTAssertEqual(
            AgeAssurancePolicy.evaluate(lowerBound: 9, upperBound: 12),
            .blockedUnderMinimumAge(minimumAge: 13)
        )
        XCTAssertTrue(AgeAssurancePolicy.evaluate(lowerBound: nil, upperBound: 12).isBlocked)
    }

    func testEvaluateAllowsThirteenAndOlderAndFailOpenUnknowns() {
        XCTAssertEqual(AgeAssurancePolicy.evaluate(lowerBound: 13, upperBound: 15), .allowed)
        XCTAssertEqual(AgeAssurancePolicy.evaluate(lowerBound: 16, upperBound: 17), .allowed)
        XCTAssertEqual(AgeAssurancePolicy.evaluate(lowerBound: 18, upperBound: nil), .allowed)
        XCTAssertEqual(AgeAssurancePolicy.evaluate(lowerBound: nil, upperBound: nil), .allowed)
        XCTAssertEqual(AgeAssurancePolicy.evaluate(lowerBound: nil, upperBound: 18), .allowed)
        XCTAssertEqual(AgeAssurancePolicy.evaluate(lowerBound: 10, upperBound: 15), .allowed)
        XCTAssertFalse(AgeAssurancePolicy.evaluate(lowerBound: 13, upperBound: 15).isBlocked)
    }

    func testDeclinedSharingDoesNotBlock() {
        XCTAssertEqual(AgeAssurancePolicy.evaluateDeclinedSharing(), .allowed)
    }

    func testShouldRequestAgeRangeRespectsDistributionAndEligibility() {
        XCTAssertFalse(
            AgeAssurancePolicy.shouldRequestAgeRange(
                isStoreDistribution: false,
                requiredDeclaredAgeRange: true,
                isEligibleForAgeFeatures: true
            )
        )
        XCTAssertFalse(
            AgeAssurancePolicy.shouldRequestAgeRange(
                isStoreDistribution: false,
                requiredDeclaredAgeRange: false,
                isEligibleForAgeFeatures: false
            )
        )
        XCTAssertFalse(
            AgeAssurancePolicy.shouldRequestAgeRange(
                isStoreDistribution: true,
                requiredDeclaredAgeRange: false,
                isEligibleForAgeFeatures: false
            )
        )
        XCTAssertTrue(
            AgeAssurancePolicy.shouldRequestAgeRange(
                isStoreDistribution: true,
                requiredDeclaredAgeRange: true,
                isEligibleForAgeFeatures: false
            )
        )
        XCTAssertTrue(
            AgeAssurancePolicy.shouldRequestAgeRange(
                isStoreDistribution: true,
                requiredDeclaredAgeRange: false,
                isEligibleForAgeFeatures: true
            )
        )
    }

    @MainActor
    func testGateModelIgnoresNonStoreDistributionsWithoutCallingFetcher() async {
        let model = DeclaredAgeRangeGateModel()
        var callCount = 0

        await model.performCheck(isStoreDistribution: false) {
            callCount += 1
            return .blockedUnderMinimumAge(minimumAge: 13)
        }

        XCTAssertEqual(callCount, 0)
        XCTAssertFalse(model.isBlocked)
        XCTAssertEqual(model.evaluation, .allowed)
        XCTAssertFalse(model.hasCompletedInitialCheck)
    }

    @MainActor
    func testGateModelBlocksOnceAndAllowsForcedRetryToUnblock() async {
        let model = DeclaredAgeRangeGateModel()
        var callCount = 0

        await model.performCheck(isStoreDistribution: true) {
            callCount += 1
            return .blockedUnderMinimumAge(minimumAge: 13)
        }

        XCTAssertEqual(callCount, 1)
        XCTAssertTrue(model.isBlocked)
        XCTAssertEqual(model.evaluation, .blockedUnderMinimumAge(minimumAge: 13))
        XCTAssertTrue(model.hasCompletedInitialCheck)

        // Subsequent non-forced check should not re-invoke fetcher.
        await model.performCheck(isStoreDistribution: true) {
            callCount += 1
            return .allowed
        }
        XCTAssertEqual(callCount, 1)
        XCTAssertTrue(model.isBlocked)

        // Forced retry (user taps "Check Again") re-evaluates and unblocks when >= 13.
        await model.performCheck(force: true, isStoreDistribution: true) {
            callCount += 1
            return .allowed
        }
        XCTAssertEqual(callCount, 2)
        XCTAssertFalse(model.isBlocked)
        XCTAssertEqual(model.evaluation, .allowed)
    }
}
