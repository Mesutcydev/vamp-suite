import AVFoundation
import CoreMedia
import VideoToolbox
import XCTest
@testable import ClientiOS
import SharedModels

final class PictureInPicturePolicyTests: XCTestCase {
    // MARK: - Background disconnect gating

    func testBackgroundDisconnectKeptAliveWhenPiPActiveOrStarting() {
        XCTAssertEqual(
            PictureInPictureBackgroundPolicy.actionOnEnterBackground(
                phase: .receiving,
                isPiPActive: true,
                isPiPStarting: false,
                canAutoStartPiP: false
            ),
            .keepAlive
        )
        XCTAssertEqual(
            PictureInPictureBackgroundPolicy.actionOnEnterBackground(
                phase: .receiving,
                isPiPActive: false,
                isPiPStarting: true,
                canAutoStartPiP: false
            ),
            .keepAlive
        )
    }

    func testBackgroundDisconnectUsesGraceWindowWhenAutoPiPArmed() {
        XCTAssertEqual(
            PictureInPictureBackgroundPolicy.actionOnEnterBackground(
                phase: .receiving,
                isPiPActive: false,
                isPiPStarting: false,
                canAutoStartPiP: true
            ),
            .graceWindow
        )
    }

    func testBackgroundDisconnectImmediateWhenPiPInactiveAndNotArmed() {
        XCTAssertEqual(
            PictureInPictureBackgroundPolicy.actionOnEnterBackground(
                phase: .receiving,
                isPiPActive: false,
                isPiPStarting: false,
                canAutoStartPiP: false
            ),
            .disconnectImmediately
        )
    }

    func testBackgroundDisconnectAlwaysTearsDownMidHandshakePhases() {
        let midHandshake: [ClientSessionCoordinator.SessionPhase] = [
            .connecting, .signalingConnected, .negotiating, .waitingForMedia
        ]
        for phase in midHandshake {
            XCTAssertEqual(
                PictureInPictureBackgroundPolicy.actionOnEnterBackground(
                    phase: phase,
                    isPiPActive: true,
                    isPiPStarting: true,
                    canAutoStartPiP: true
                ),
                .disconnectImmediately,
                "Mid-handshake phase \(phase) must still tear down in background"
            )
        }
    }

    func testBackgroundDisconnectNoOpsWhenIdleOrError() {
        for phase: ClientSessionCoordinator.SessionPhase in [.idle, .error] {
            XCTAssertEqual(
                PictureInPictureBackgroundPolicy.actionOnEnterBackground(
                    phase: phase,
                    isPiPActive: false,
                    isPiPStarting: false,
                    canAutoStartPiP: false
                ),
                .keepAlive
            )
        }
    }

    func testClosingPiPWhileBackgroundedDisconnectsSession() {
        XCTAssertTrue(
            PictureInPictureBackgroundPolicy.shouldDisconnectOnPiPStop(
                isApplicationInBackground: true,
                phase: .receiving
            )
        )
        XCTAssertFalse(
            PictureInPictureBackgroundPolicy.shouldDisconnectOnPiPStop(
                isApplicationInBackground: false,
                phase: .receiving
            )
        )
        XCTAssertFalse(
            PictureInPictureBackgroundPolicy.shouldDisconnectOnPiPStop(
                isApplicationInBackground: true,
                phase: .idle
            )
        )
    }

    // MARK: - Auto-PiP & App Lock privacy guard

    func testAutoStartPiPRequiresAllPreconditions() {
        XCTAssertTrue(
            PictureInPictureAutoStartPolicy.canAutoStart(
                userPreferenceEnabled: true,
                appLockEnabled: false,
                hostLocked: false,
                hasDecodedFrame: true
            )
        )
        XCTAssertFalse(
            PictureInPictureAutoStartPolicy.canAutoStart(
                userPreferenceEnabled: true,
                appLockEnabled: true,
                hostLocked: false,
                hasDecodedFrame: true
            ),
            "App Lock must suppress auto-PiP so the desktop never leaks over other apps"
        )
        XCTAssertFalse(
            PictureInPictureAutoStartPolicy.canAutoStart(
                userPreferenceEnabled: true,
                appLockEnabled: false,
                hostLocked: true,
                hasDecodedFrame: true
            )
        )
        XCTAssertFalse(
            PictureInPictureAutoStartPolicy.canAutoStart(
                userPreferenceEnabled: false,
                appLockEnabled: false,
                hostLocked: false,
                hasDecodedFrame: true
            )
        )
        XCTAssertFalse(
            PictureInPictureAutoStartPolicy.canAutoStart(
                userPreferenceEnabled: true,
                appLockEnabled: false,
                hostLocked: false,
                hasDecodedFrame: false
            )
        )
    }

    func testAutoStartPreferenceDefaultsTrueAndPersists() {
        let suiteName = "com.mesutcy.remotedesktop.tests.pip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(PictureInPicturePreferences.isAutoStartEnabled(defaults: defaults))
        defaults.set(false, forKey: PictureInPicturePreferences.autoStartKey)
        XCTAssertFalse(PictureInPicturePreferences.isAutoStartEnabled(defaults: defaults))
        defaults.set(true, forKey: PictureInPicturePreferences.autoStartKey)
        XCTAssertTrue(PictureInPicturePreferences.isAutoStartEnabled(defaults: defaults))
    }

    // MARK: - Shared AVAudioSession policy

    @MainActor
    func testSessionAudioPolicyPrioritiesAndNonMixablePiP() {
        XCTAssertNil(SessionAudioPolicy.configuration(for: []))

        let remoteOnly = SessionAudioPolicy.configuration(for: [.remoteAudio])
        XCTAssertEqual(remoteOnly?.category, .playback)
        XCTAssertEqual(remoteOnly?.mode, .default)
        XCTAssertEqual(remoteOnly?.mixWithOthers, true)

        let pipOnly = SessionAudioPolicy.configuration(for: [.pictureInPicture])
        XCTAssertEqual(pipOnly?.category, .playback)
        XCTAssertEqual(pipOnly?.mode, .moviePlayback)
        XCTAssertEqual(pipOnly?.mixWithOthers, false)

        let pipAndRemote = SessionAudioPolicy.configuration(for: [.remoteAudio, .pictureInPicture])
        XCTAssertEqual(pipAndRemote, pipOnly, "PiP non-mixable playback must take precedence over inline mixWithOthers")

        let dictationActive = SessionAudioPolicy.configuration(for: [.remoteAudio, .pictureInPicture, .dictation])
        XCTAssertEqual(dictationActive?.category, .playAndRecord)
        XCTAssertEqual(dictationActive?.mode, .measurement)
        XCTAssertEqual(dictationActive?.defaultToSpeaker, true)
    }

    @MainActor
    func testReleasingRemoteAudioDoesNotDropActivePiPConsumer() {
        let policy = SessionAudioPolicy()
        policy.acquire(.remoteAudio)
        policy.acquire(.pictureInPicture)
        policy.release(.remoteAudio)

        XCTAssertTrue(policy.activeConsumers.contains(.pictureInPicture))
        XCTAssertEqual(
            SessionAudioPolicy.configuration(for: policy.activeConsumers)?.mixWithOthers,
            false
        )
        policy.release(.pictureInPicture)
        XCTAssertTrue(policy.activeConsumers.isEmpty)
    }

    // MARK: - VideoToolbox & display layer recovery

    func testVideoFrameDecoderFlagsInvalidatedSessionStatusesForReset() {
        XCTAssertTrue(VideoFrameDecoder.shouldResetSessionOnDecodeStatus(kVTInvalidSessionErr))
        XCTAssertTrue(VideoFrameDecoder.shouldResetSessionOnDecodeStatus(kVTVideoDecoderMalfunctionErr))
        XCTAssertFalse(VideoFrameDecoder.shouldResetSessionOnDecodeStatus(noErr))
        XCTAssertFalse(VideoFrameDecoder.shouldResetSessionOnDecodeStatus(kVTVideoDecoderBadDataErr))
    }

    func testVideoLayerPresenterConfiguresRunningControlTimebaseIdempotently() {
        let layer = AVSampleBufferDisplayLayer()
        XCTAssertNil(layer.controlTimebase)

        VideoLayerPresenter.configureControlTimebase(for: layer)
        let first = layer.controlTimebase
        XCTAssertNotNil(first)
        if let first {
            XCTAssertEqual(CMTimebaseGetRate(first), 1.0, accuracy: 0.001)
        }

        VideoLayerPresenter.configureControlTimebase(for: layer)
        XCTAssertTrue(layer.controlTimebase === first, "Repeat calls must keep the existing timebase")
    }
}
