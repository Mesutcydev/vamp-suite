import XCTest
@testable import EncodeEngine

/// The LTR loss-feedback loop has to be bounded: client loss reports arrive many
/// times a second, but a forced IDR + reference invalidation is expensive and can
/// only help once per recovery window. These tests pin the trigger thresholds,
/// the shared one-second rate limit, and the "clear state once loss recovers"
/// transition.
final class LTRLossRecoveryTests: XCTestCase {

    // MARK: - Triggers

    func testHighLossTriggersOneRecoveryPerSecond() {
        var controller = LTRRecoveryController()

        XCTAssertEqual(controller.observe(lossPermille: 80, now: 0), .recover(.highLoss))
        XCTAssertTrue(controller.isRecovering)
        XCTAssertEqual(controller.recoveryCount, 1)

        // Same loss during the rate-limit window must not stack another IDR.
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 0.25), .none)
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 0.9), .none)
        XCTAssertEqual(controller.recoveryCount, 1)

        // Once the window elapses with loss still high, one more recovery is allowed.
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 1.0), .recover(.highLoss))
        XCTAssertEqual(controller.recoveryCount, 2)
    }

    func testModerateSteadyLossDoesNotForceKeyframes() {
        var controller = LTRRecoveryController()
        // 30–45‰ is congestion for the bitrate controller but below the 50‰ LTR
        // recovery threshold; steady loss at that level must not trigger an IDR storm.
        for index in 0..<40 {
            XCTAssertEqual(
                controller.observe(lossPermille: 40, now: 0.25 * Double(index)),
                .none
            )
        }
        XCTAssertEqual(controller.recoveryCount, 0)
        XCTAssertFalse(controller.isRecovering)
    }

    func testSharpRiseTriggersRecoveryBelowAbsoluteThreshold() {
        var controller = LTRRecoveryController()

        // Baseline at 5‰, then a 40‰ jump to 45‰ (still under the 50‰ absolute limit).
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 0), .none)
        XCTAssertEqual(controller.observe(lossPermille: 45, now: 0.25), .recover(.sharpRise))
        XCTAssertEqual(controller.recoveryCount, 1)
    }

    func testStaleBaselineDoesNotCountAsSharpRise() {
        var controller = LTRRecoveryController()

        XCTAssertEqual(controller.observe(lossPermille: 0, now: 0), .none)
        // Far outside the 2 s sharp-rise window: this is a new level, not a jump.
        XCTAssertEqual(controller.observe(lossPermille: 45, now: 10), .none)
        XCTAssertEqual(controller.recoveryCount, 0)
    }

    func testSustainedHighLossIsBoundedToOneRecoveryPerSecond() {
        var controller = LTRRecoveryController()
        var recoveries = 0
        // 10 seconds of 250 ms samples at 12% loss → at most 10 forced recoveries.
        for index in 0..<40 {
            if case .recover = controller.observe(lossPermille: 120, now: 0.25 * Double(index)) {
                recoveries += 1
            }
        }
        XCTAssertEqual(recoveries, 10)
        XCTAssertEqual(controller.recoveryCount, 10)
    }

    // MARK: - Recovery state

    func testRecoveryStateClearsAfterLossSettlesForHoldWindow() {
        var controller = LTRRecoveryController()

        XCTAssertEqual(controller.observe(lossPermille: 80, now: 0), .recover(.highLoss))

        // Loss drops, but must stay low for the 2 s hold window before clearing.
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 0.5), .none)
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 1.5), .none)
        XCTAssertTrue(controller.isRecovering)

        XCTAssertEqual(controller.observe(lossPermille: 5, now: 2.5), .recovered)
        XCTAssertFalse(controller.isRecovering)
        XCTAssertEqual(controller.recoveryCount, 1)

        // Healthy samples after clearing emit nothing further…
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 5.0), .none)
        XCTAssertEqual(controller.observe(lossPermille: 0, now: 5.25), .none)

        // …and a fresh spike can trigger again.
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 6.0), .recover(.highLoss))
        XCTAssertEqual(controller.recoveryCount, 2)
    }

    func testFreshSpikeDuringHoldResetsRecoveryClearTimer() {
        var controller = LTRRecoveryController()

        XCTAssertEqual(controller.observe(lossPermille: 80, now: 0), .recover(.highLoss))
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 0.5), .none)
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 1.5), .none)

        // Spike arrives before the 2 s hold completes: recovery stays active and
        // the rate limit (1 s since t=0) allows another recovery.
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 2.0), .recover(.highLoss))
        XCTAssertEqual(controller.recoveryCount, 2)
        XCTAssertTrue(controller.isRecovering)

        // Hold timer restarted from the new recovery: needs a full 2 s of calm.
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 2.25), .none)
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 3.25), .none)
        XCTAssertEqual(controller.observe(lossPermille: 5, now: 4.25), .recovered)
        XCTAssertFalse(controller.isRecovering)
    }

    // MARK: - Shared budget

    func testClientKeyframeRequestSharesTheRateLimit() {
        var controller = LTRRecoveryController()

        // A client repair keyframe was just forced at t=10.
        controller.registerRecovery(at: 10)
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 10.5), .none)
        XCTAssertEqual(controller.recoveryCount, 0)

        // After the shared 1 s window the loss loop may recover.
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 11.0), .recover(.highLoss))
        XCTAssertEqual(controller.recoveryCount, 1)
    }

    func testResetClearsPerSessionState() {
        var controller = LTRRecoveryController()
        _ = controller.observe(lossPermille: 80, now: 0)
        XCTAssertTrue(controller.isRecovering)

        controller.reset()
        XCTAssertFalse(controller.isRecovering)
        XCTAssertEqual(controller.recoveryCount, 0)

        // Fresh state: no previous baseline, no rate limit carried over.
        XCTAssertEqual(controller.observe(lossPermille: 80, now: 0), .recover(.highLoss))
        XCTAssertEqual(controller.recoveryCount, 1)
    }

    // MARK: - Encoder protocol fallback

    func testInvalidateReferenceFramesFallsBackToForceKeyframe() {
        let encoder = FakeEncoderPipeline()

        encoder.invalidateReferenceFrames()
        XCTAssertEqual(encoder.forceKeyframeCount, 1)

        // Acknowledging an LTR token is a safe no-op on encoders without an LTR path.
        encoder.acknowledgeLongTermReference(token: 42)
        encoder.acknowledgeLongTermReference(token: 42)
        XCTAssertEqual(encoder.forceKeyframeCount, 1)
    }
}
