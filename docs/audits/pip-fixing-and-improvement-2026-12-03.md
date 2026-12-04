# Picture in Picture (PiP) — Fixing & Improvement Audit

Date: 2026-12-03. Scope: end-to-end Picture in Picture implementation across the active Vamp client suite — Vamp Control iOS (`Sources/ClientiOS`), Vamp Stream iOS (`Sources/VampStream`, `vampstream-project.yml`), built-in macOS Screen Sharing (`ScreenSharingSessionView`), and Vamp Control macOS (`MacClient`).

## Executive summary

Picture in Picture is currently wired only inside Vamp Control iOS's Sync desktop view (`MirrorFullscreenStreamView`), and **it cannot function in the background today**. A single unconditional `UIApplication.didEnterBackgroundNotification` disconnect in `ClientAppEnvironment` tears down the WebRTC session, dismisses the fullscreen view, deactivates `AVAudioSession`, and flushes the `AVSampleBufferDisplayLayer` the moment the user leaves the app.

Even with background disconnect fixed, five additional structural bugs prevent reliable PiP: VideoToolbox decoder death on `kVTInvalidSessionErr` during background transitions, layer dismantling on fold/rotation/minimize while PiP owns the layer, `AVAudioSession` coupling (`.mixWithOthers`, no independent activation, teardown on `onDisappear`), an App Lock privacy bypass via unconditionally enabled `canStartPictureInPictureAutomaticallyFromInline`, and an incomplete `AVPictureInPictureController` / `AVPictureInPictureSampleBufferPlaybackDelegate` contract (missing restore handler, useless seek controls, no-op Play/Pause, silent failures, invalid PTS). Beyond fixes, high-value improvements include lifting PiP ownership to the session level, adapting stream quality and suppressing secondary displays while in PiP, surfacing PiP controls cleanly, and bringing PiP to Vamp Stream / app-window streaming.

## Evidence and limits

Source-based audit of:
- `Sources/ClientiOS/VideoFrameDecoderView.swift`
- `Sources/ClientiOS/ClientAppEnvironment.swift`
- `Sources/ClientiOS/ClientiOSApp.swift`
- `Sources/ClientiOS/ClientAudioRenderer.swift`
- `Sources/ClientiOS/VoiceDictationService.swift`
- `Sources/ClientiOS/AppLockService.swift`
- `Sources/ClientiOS/BackgroundKeepaliveService.swift`
- `Sources/ClientiOS/ClientSessionCoordinator.swift`
- `Sources/ClientiOS/AppStreamBrowserView.swift`
- `Sources/ClientiOS/Views/Screens/MirrorScreen.swift`
- `Sources/ClientiOS/Views/Control/ControlHomeView.swift`
- `Sources/ClientiOS/Views/Control/ScreenSharingSessionView.swift`
- `Sources/ClientiOS/Views/Control/DailyStreamingUsage.swift`
- `Sources/VampStream/VampStreamApp.swift`, `BeetCodeRemoteView.swift`, `VampStream-Info.plist`
- `MacClient/Sources/MacVideoStreamView.swift`, `MacRemoteSessionView.swift`
- `Configuration/ClientiOS-Info.plist`, `project.yml`, `vampstream-project.yml`

No app code was modified during this audit, and no live physical iOS/iPadOS PiP session was executed. Platform behavior notes (`AVPictureInPictureController`, `AVAudioSession`, `VTDecompressionSession`) are verified against Apple's AVKit/AVFoundation/VideoToolbox contracts; final validation requires a physical device (the iOS Simulator does not faithfully reproduce background socket suspension, hardware `VTDecompressionSession` reclamation, or full PiP audio routing).

## What is already sound (checked, not changed)

- **Background audio capability in Vamp Control iOS**: `UIBackgroundModes: [audio]` is declared in both `Configuration/ClientiOS-Info.plist:48-51` and `project.yml:182-183` (so `xcodegen` preserves it).
- **Zero-copy `AVSampleBufferDisplayLayer` rendering**: `VideoDisplayUIView` (`VideoFrameDecoderView.swift:893-921`) is already backed by `AVSampleBufferDisplayLayer`, which is the right primitive for `AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)` — no `AVPlayer` fake-MP4 hack is needed.
- **Un-coalesced frame fan-out**: `VideoRendererViewModel.framePublisher` (`VideoFrameDecoderView.swift:597`) delivers decoded `CVPixelBuffer`s directly without SwiftUI `@Published` diffing, and `VideoLayerPresenter` (`VideoFrameDecoderView.swift:734-835`) properly migrates to iOS 18 `sampleBufferRenderer` APIs and tracks EDR/HDR10 state.
- **View-only PiP safety boundary**: `RemotePictureInPictureController` (`VideoFrameDecoderView.swift:923-925`) explicitly documents that PiP is view-only with no remote-control hooks, aligning with the repository's safety contract.
- **Host-side quality adjust cooldown**: `ClientSessionCoordinator.setPreferredQuality(_:)` / `sendQualityAdjust` (`ClientSessionCoordinator.swift:2270-2310`) already models the host's 10-second quality-change rate limit, giving PiP bandwidth scaling a safe foundation.

## Prioritized findings

Priority levels: **P0** = completely breaks PiP or violates a security/privacy guarantee; **P1** = breaks PiP reliability or causes stuck/black windows in common flows; **P2** = UX, lifecycle polish, efficiency, or App Review risk; **P3** = cross-app parity and higher-order improvements.

| Priority | Finding & evidence | Recommendation | Acceptance |
| --- | --- | --- | --- |
| **P0** | **Backgrounding unconditionally kills the session during PiP.** `ClientAppEnvironment.startForegroundReconnectObservation()` (`Sources/ClientiOS/ClientAppEnvironment.swift:394-412`) calls `sessionCoordinator.disconnect()` on every `UIApplication.didEnterBackgroundNotification` for `.receiving`. That transitions `phase` to `.idle`, which sets `destination = nil` (`ControlHomeView.swift:426-432`), runs `MirrorFullscreenStreamView.onDisappear` (`MirrorScreen.swift:330-348`), stops `audioRenderer` (deactivating `AVAudioSession` at `ClientAudioRenderer.swift:169`), and dismantles + flushes `VideoDisplayUIView` (`VideoFrameDecoderView.swift:881-884`). | Gate the background disconnect on PiP state: when PiP is active **or transitioning to start** (`isActive \|\| isStarting`), keep the `.receiving` session alive in background. Subscribe to PiP stop: if PiP ends while `UIApplication.shared.applicationState == .background`, immediately run the clean `disconnect()` and stop `DailyStreamingUsage` so sockets are never left dangling. Keep existing disconnect behavior for non-`.receiving` handshake phases (`.connecting`, `.signalingConnected`, `.negotiating`, `.waitingForMedia`). | Starting PiP manually or swiping home (when auto-PiP is on) keeps live Mac video updating smoothly over the Home Screen and other apps; tapping X on the PiP window disconnects cleanly within 1 s and stops usage metering. |
| **P0** | **App Lock privacy bypass via hardcoded auto-PiP.** `RemotePictureInPictureController.attach(to:)` (`VideoFrameDecoderView.swift:950`) unconditionally sets `canStartPictureInPictureAutomaticallyFromInline = true`, even when `AppLockService.isEnabled` is `true` or `sessionCoordinator.hostLockState == .lockedOrLoginWindow`. `ClientiOSApp.swift:77-84` intentionally hides the live Mac screen behind `AppLockPrivacyCover` whenever `scenePhase != .active`, yet auto-PiP floats the unlocked Mac screen over other apps and past the 15-second Face ID grace period. | Bind `canStartPictureInPictureAutomaticallyFromInline` to `userAutoPiPEnabled && !appLock.isEnabled && hostLockState != .lockedOrLoginWindow && hasDecodedFrame`. When `appLock.isLocked` becomes `true` or `hostLockState == .lockedOrLoginWindow`, immediately call `stopPictureInPicture()` (and suppress manual start while locked). Add an opt-in/opt-out **Auto-start Picture in Picture** toggle in `ControlSettingsView`. | With App Lock enabled, swiping away never auto-launches PiP and shows only `AppLockPrivacyCover` in the switcher. If the Mac locks mid-PiP, PiP closes immediately instead of displaying a frozen frame. |
| **P1** | **Decoder permanently wedges on `kVTInvalidSessionErr` across background/PiP transitions.** In `VideoFrameDecoder.decode(_:)` (`VideoFrameDecoderView.swift:307-320`), `decodeStatus == kVTInvalidSessionErr` (`-12903`) — which iOS VideoToolbox routinely returns when hardware contexts are reclaimed on background/PiP transitions — is explicitly ignored (no log, no teardown, no keyframe request). Because the failure is synchronous, `_callbackFailuresSinceSuccess` stays `0`, so the next keyframe with identical SPS/PPS evaluates `needsReset == false` (`VideoFrameDecoderView.swift:196-205`) and never rebuilds the session. | Handle `kVTInvalidSessionErr` (and `kVTVideoDecoderMalfunctionErr`) explicitly: invalidate/teardown `decompressionSession`, clear `formatDescription` (or mark `needsSessionRebuild = true`), log the recovery, and call `requestKeyframeRecovery()`. Also check `layer.sampleBufferRenderer.requiresFlushToResumeDecoding` (iOS 18+) before enqueueing in `VideoLayerPresenter.present` (`VideoFrameDecoderView.swift:758`) and flush + request a keyframe when true. | Repeatedly backgrounding into PiP, locking/unlocking the phone, and returning to foreground recovers video automatically within one keyframe without manual reconnect. |
| **P1** | **Dismantling `VideoFrameRendererView` blacks out active PiP (rotation, Duo fold, minimize).** `RemotePictureInPictureController` is a `@StateObject` inside `MirrorFullscreenStreamView` (`MirrorScreen.swift:69`) attached to an ephemeral `VideoDisplayUIView.displayLayer`. On iPhone Duo fold/unfold (`MirrorScreen.swift:187-191` swaps `deckStreamContent` ↔ `classicStreamContent`), minimize to Home (`destination = nil`), or switching to Apps, `dismantleUIView` (`VideoFrameDecoderView.swift:881-884`) cancels `framePublisher` and calls `display(pixelBuffer: nil)` (flushing the layer). Meanwhile `attach(to:)` (`VideoFrameDecoderView.swift:942`) skips re-attaching while `isPictureInPictureActive == true`, stranding the PiP window on a permanently unsubscribed, flushed black layer. | Hoist `RemotePictureInPictureController` ownership out of `MirrorFullscreenStreamView` up to `ControlHomeView` (alongside `renderer: VideoRendererViewModel`), and either: (a) keep a single stable `AVSampleBufferDisplayLayer` (or stable `UIView` wrapper) across layout/fold transitions while `MirrorFullscreenStreamView` is mounted, OR (b) use a dedicated PiP-managed layer that stays subscribed to `renderer.framePublisher` for the duration of active PiP even when minimized to Home or folded. Never flush a layer while `AVPictureInPictureController` owns it; stop PiP explicitly on session end (`closeSession` / paywall cap). | Folding/unfolding iPhone Duo, rotating orientation, or minimizing `MirrorFullscreenStreamView` to Home while PiP is active keeps the PiP video continuously live with zero black freeze. |
| **P1** | **Incomplete `AVPictureInPictureController` & playback delegate contract.** In `VideoFrameDecoderView.swift:935-1024`: (1) `restoreUserInterfaceForPictureInPictureStopWithCompletionHandler` is unimplemented, so tapping Restore in PiP cannot reopen `MirrorFullscreenStreamView` if minimized or dismissed; (2) `requiresLinearPlayback` is never set to `true`, causing AVKit to render useless ±10s/15s skip buttons wired to a no-op `skipByInterval`; (3) `pictureInPictureControllerTimeRangeForPlayback` returns `.zero ... .positiveInfinity` instead of `.negativeInfinity ... .positiveInfinity` (live-stream sentinel); (4) `setPlaying(_:)` is a no-op while `isPlaybackPaused` always returns `false`, making the Play/Pause button in PiP unresponsive; (5) `failedToStartPictureInPictureWithError` swallows the error with zero logging or user feedback; (6) `willStopPictureInPicture` is not tracked and `invalidatePlaybackState()` is never called; (7) no `stop()` / `detach()` cleanup exists when sessions end. | (1) Implement `restoreUserInterfaceForPictureInPictureStopWithCompletionHandler` with a callback to `ControlHomeView` to ensure `destination = .sync` (after App Lock if needed) before calling `completionHandler(true)`. (2) Set `controller.requiresLinearPlayback = true`. (3) Return `CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)` for live streaming. (4) Wire `setPlaying(_:)` to an actual `isPausedInPiP` state (freeze frame presentation + mute audio when paused, resume + request keyframe when playing) and call `controller.invalidatePlaybackState()` on state/frame changes. (5) Log `failedToStartPictureInPictureWithError` via `Logger` and surface a brief status toast. (6) Add `stop()` + `detach()` invoked on session close, error, host lock, and daily usage cap expiry (`ControlHomeView.swift:389-395`). | PiP overlay shows no skip ±10s buttons; tapping Play/Pause visibly freezes/resumes video and mutes/unmutes audio; tapping Restore reliably brings back the fullscreen session view; failures log diagnostics and notify the user. |
| **P1** | **`AVAudioSession` configuration breaks PiP reliability and independence.** `RemotePictureInPictureController` never configures `AVAudioSession`; it piggybacks on `ClientAudioRenderer` (`ClientAudioRenderer.swift:283`), which sets `.playback` with `[.mixWithOthers]`, starts asynchronously (`DispatchQueue.main.async`), and calls `setActive(false)` unconditionally on `MirrorFullscreenStreamView.onDisappear` (`ClientAudioRenderer.swift:169`). `VoiceDictationService.swift:103` also overwrites the category with `[.mixWithOthers]`. On iOS, `.mixWithOthers` conflicts with non-mixable background media / automatic inline PiP heuristics, and if `ClientAudioRenderer` fails to start or isn't present (e.g. `AppStreamBrowserView`), no active `.playback` session exists at all. | Centralize iOS `AVAudioSession` policy in a small `SessionAudioPolicy` helper shared by `ClientAudioRenderer`, `RemotePictureInPictureController`, and `VoiceDictationService`: activate `.playback` (mode `.moviePlayback` or `.default`) **without** `.mixWithOthers` before starting PiP (or while PiP is active/armed), and only deactivate the audio session when *neither* `ClientAudioRenderer` *nor* active PiP needs it. | PiP starts reliably even when the Mac produces no audio, when audio is muted in Vamp Control, or immediately after dictation ends; backgrounding does not drop audio session focus prematurely. |
| **P1** | **Invalid `CMSampleBuffer` presentation timestamps in `VideoLayerPresenter`.** `VideoLayerPresenter.present` (`VideoFrameDecoderView.swift:771-773`) creates every sample buffer with `presentationTimeStamp: .invalid` and relies solely on `kCMSampleAttachmentKey_DisplayImmediately`. While tolerated inline, `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` expects monotonic valid PTS values (paired with a running `CMTimebase` or host clock) for reliable PiP transitions, render-size updates, and avoiding intermittent black frames on entry/exit. | Stamp each `CMSampleBuffer` with a valid monotonic `presentationTimeStamp` (e.g. `CMClockGetTime(CMClockGetHostTimeClock())` on a host-clock `controlTimebase` set to rate `1.0`, or monotonic decode PTS) while keeping `kCMSampleAttachmentKey_DisplayImmediately = true` for zero-buffer latency. | PiP entry/exit animations and display aspect-ratio changes never flash black or hang on the spinner across iOS 18+ devices. |
| **P2** | **In-app UX when PiP is active: accidental remote input, buried entry point, ungated button, dead code.** (1) When PiP is active while Vamp Control stays in the foreground, `MirrorFullscreenGestureView` (`MirrorScreen.swift:1204-1268`) stays hit-testable over the empty video surface — tapping it sends unintended clicks to the Mac, and there is no standard "Playing in Picture in Picture" placeholder with a Restore button. (2) The only reachable PiP button is 3 taps deep (`More → Picture → Picture in Picture`, `MirrorScreen.swift:1413`), is NOT disabled/hidden when `!pictureInPicture.isPossible` or `!AVPictureInPictureController.isPictureInPictureSupported()`, uses hardcoded `"pip"` instead of `"pip.enter"` / `"pip.exit"`, and uses inconsistent copy (`"Close Picture in Picture"` vs `"Stop Picture in Picture"` vs `"Exit Picture in Picture"`). (3) `modernStreamContent` (`MirrorScreen.swift:608-1077`) is unreachable dead code holding two orphaned PiP buttons (`lines 962, 1014`). | (1) When `pictureInPicture.isActive`, disable `MirrorFullscreenGestureView` hit-testing and render a clean dark placeholder (`"Streaming in Picture in Picture"` + `"Return to full screen"` button) matching Apple HIG. (2) Gate the PiP button on `AVPictureInPictureController.isPictureInPictureSupported()` (hide if unsupported) and `.disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)`. Standardize label (`"Picture in Picture"` / `"Exit Picture in Picture"`) and symbol (`"pip.enter"` / `"pip.exit"`). Consider promoting PiP to a top-level item in the `More` menu (2 taps instead of 3) or an optional bar quick-action on iPad/wide layouts. (3) Remove or archive dead `modernStreamContent` if no longer planned. | Unsupported contexts hide PiP; before first frame the action is disabled rather than silently dead; tapping the foreground canvas during PiP cannot click the remote Mac; returning to full screen is one tap. |
| **P2** | **Cropped PiP picture when Display Mode is `.fillScreen`.** `VideoDisplayUIView.updateDisplayMode` (`VideoFrameDecoderView.swift:907-911`) sets `displayLayer.videoGravity = .resizeAspectFill` in Fill Screen mode. When that layer enters PiP, the small floating window crops the Mac desktop edges instead of showing the full screen. | Force `displayLayer.videoGravity = .resizeAspect` when PiP starts (in `willStart`) and restore the user's `displayMode` gravity on `didStop`. Reset `viewportZoom` / `viewportOffset` (or decouple inline zoom from PiP animation source rect) cleanly if zoomed in. | Entering PiP from Fill Screen mode always shows the complete Mac screen uncropped in the PiP window, and exiting restores Fill Screen. |
| **P2** | **Wasted bandwidth, battery, and decode work during PiP.** `pictureInPictureController(_:didTransitionToRenderSize:)` (`VideoFrameDecoderView.swift:1014-1017`) is empty. While streaming into a ~200×112 pt PiP window: (1) the Mac keeps encoding full 4K/60fps (`ultra`/`quality`), wasting battery and Tailscale/cellular bandwidth; (2) if "Show All Displays" (`MultiDisplayRenderer`) is on, secondary displays continue decoding invisibly; (3) `ControlHomeView.swift:144-149` keeps running `CIContext.createCGImage` thumbnail generation every 3 seconds in background. | (1) On `didStart` (debounced ~2–3 s so brief app switches don't burn the host's 10 s quality cooldown), send a temporary `.performance` (or `.balanced`) quality override via `ClientSessionCoordinator` without mutating `lastQualityPreset`; restore the user's preset on `didStop`. (2) Pause `MultiDisplayRenderer` secondary streams while PiP is active and restore on `didStop`. (3) Skip `ControlHostThumbnails.record` while `scenePhase != .active`. | Active PiP bitrate drops to `.performance` tier after 3 s, secondary decoders stop, and full user quality + multi-display resume automatically upon exiting PiP. |
| **P2** | **Zero automated test coverage for PiP state, gating, and recovery.** No unit tests cover PiP lifecycle, background disconnect suppression, App Lock interaction, or `kVTInvalidSessionErr` decoder rebuild. | Add unit tests (using injectable protocols/policies) covering: (1) background disconnect guard (`isActive`/`isStarting` suppresses disconnect for `.receiving`, allows disconnect for `.connecting`, disconnects when PiP stops in background); (2) App Lock & host-lock auto-PiP suppression; (3) `VideoFrameDecoder` recovery after `kVTInvalidSessionErr`; (4) PiP quality-override save/restore without clobbering `lastQualityPreset`. | New unit tests pass in `swift test` and `VampStreamTests`, locking in every P0/P1 regression guard. |
| **P3** | **No PiP in App-Window Streaming (`AppStreamBrowserView` — Vamp Control Apps mode & Vamp Stream).** `AppStreamBrowserView.swift:469` passes `pictureInPicture: nil` and `AppStreamBrowserView.swift:152-161` unconditionally calls `rendererVM.stopReceiving()` whenever `scenePhase != .active`. Furthermore, `VampStream` lacks `UIBackgroundModes: [audio]` (`vampstream-project.yml:62-84`, `Sources/VampStream/VampStream-Info.plist`) and sets `UIRequiresFullScreen: true` (`VampStream-Info.plist:37`), which restricts iPad multitasking/PiP. `BeetCodeRemoteView.swift:186-198` (Companion/Assistant) similarly stops its renderer when inactive. | Single-window streaming (watching Xcode builds, terminal logs, browsers, dashboards over other apps) is arguably Vamp's *best* PiP use case. (1) Add `UIBackgroundModes: [audio]` to `vampstream-project.yml` and regenerate `VampStream-Info.plist` (verify App Store review notes explain background audio/PiP for live app streaming). (2) Evaluate removing `UIRequiresFullScreen: true` on iPad where layout supports Split View / Slide Over. (3) Wire the upgraded `RemotePictureInPictureController` into `AppStreamBrowserView` (with a PiP toggle in the stream deck) and guard `scenePhase != .active` so `rendererVM` stays receiving while PiP is active (still disabling touch `input.isEnabled = false`). (4) Optionally wire `BeetCodeRemoteView` as well. | Streaming a single Mac app window in Vamp Stream or Vamp Control Apps mode supports floating PiP over other iOS apps, with portrait/landscape window aspect ratios reflected accurately in the PiP window. |
| **P3** | **No PiP in built-in macOS Screen Sharing (`ScreenSharingSessionView`).** `ScreenSharingSessionView.swift:38-72` renders `CGImage` directly onto `CALayer.contents`, which `AVPictureInPictureController` cannot consume. | Add an optional `CVPixelBuffer` → `AVSampleBufferDisplayLayer` bridge (only active when PiP is supported/started, or as the primary canvas backed by a pooled `CVPixelBuffer`) so built-in Screen Sharing sessions reach PiP parity with Vamp Sync sessions. | Built-in macOS Screen Sharing sessions in Vamp Control iOS offer the same PiP toggle and background viewing as Sync sessions. |
| **P3** | **No PiP / Floating Always-on-Top mini-window in Vamp Control macOS (`MacClient`).** `MacClient/Sources/MacVideoStreamView.swift:162` already renders into an `AVSampleBufferDisplayLayer`, so macOS has two viable paths: native `AVPictureInPictureController` (macOS 12+, view-only floating window) and/or an interactive floating mini-window (`NSWindow.Level.floating` with compact chrome). | Add a **Float on Top / Picture in Picture** action to the macOS View menu and session toolbar. Prefer an **always-on-top compact floating window** (`.floating` level, `.canJoinAllSpaces`, hidden titlebar chrome) for interactive monitoring, or native `AVPictureInPictureController` if view-only system PiP positioning is desired. | macOS users can keep a live Mac stream floating in a corner across Spaces while working locally. |

---

## Architecture blueprint for the P0/P1 fix

### 1. Ownership & lifecycle separation

Today `MirrorFullscreenStreamView` owns `RemotePictureInPictureController`, which breaks whenever SwiftUI swaps views (fold/unfold, minimize to Home, switching to Apps, or `.idle` dismiss).

Target ownership in Vamp Control iOS:

```text
ClientAppEnvironment
  └─ sessionCoordinator (checks `shouldKeepAliveInBackground` closure before background disconnect)

ControlHomeView (persists for the entire session lifetime)
  ├─ renderer: VideoRendererViewModel
  ├─ pictureInPicture: RemotePictureInPictureController   <-- hoisted here
  └─ MirrorFullscreenStreamView (or AppStreamBrowserView)
       └─ VideoFrameRendererView (borrows or mirrors layer; never flushes while PiP owns it)
```

Key lifecycle invariants:
1. **Background disconnect gate (`ClientAppEnvironment`)**:
   - Introduce `var shouldPreserveSessionInBackground: () -> Bool = { false }` on `ClientAppEnvironment` (wired to `pictureInPicture.shouldKeepSessionAliveInBackground`, which is `true` while `isActive || isStarting || canAutoStartNow`).
   - On `UIApplication.didEnterBackgroundNotification`:
     - Only preserve if `sessionCoordinator.phase == .receiving && shouldPreserveSessionInBackground()`.
     - Note the iOS auto-PiP race: when `canStartPictureInPictureAutomaticallyFromInline == true`, `didEnterBackgroundNotification` can arrive slightly before `willStartPictureInPicture`. Use a short grace window (~1.5 s) when `canAutoStartNow` is true: if `isActive` / `isStarting` has not become `true` after 1.5 s in `.background`, proceed with `sessionCoordinator.disconnect()` so ordinary backgrounding never leaks sockets.
   - On `pictureInPictureControllerDidStopPictureInPicture`:
     - If `UIApplication.shared.applicationState == .background` (user tapped the X close button on the floating PiP window instead of Restore), immediately call `await sessionCoordinator.disconnect()` so the session and `DailyStreamingUsage` stop cleanly.
2. **Restore UI handshake**:
   - Implement `pictureInPictureController(_:restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:)`:
     - Call `onRestoreUI { completionHandler(true) }` owned by `ControlHomeView`.
     - `ControlHomeView` ensures `destination = .sync` (or `.apps` for app-window PiP), waits one render pass if it was minimized, and invokes `completionHandler(true)` so AVKit animates the PiP window seamlessly back into the onscreen video frame.
3. **Hard-stop triggers**:
   - Explicitly call `pictureInPicture.stop()` on:
     - `closeSession()` (user Disconnect)
     - `DailyStreamingUsage` free cap expiration (`ControlHomeView.swift:389-395`)
     - `sessionCoordinator.phase` transitioning to `.error` or `.idle`
     - `sessionCoordinator.hostLockState == .lockedOrLoginWindow`
     - `appLock.isLocked == true`
     - `VideoRendererViewModel.stopReceiving()`

### 2. Audio session coordination (`SessionAudioPolicy`)

`ClientAudioRenderer`, `RemotePictureInPictureController`, and `VoiceDictationService` currently compete over `AVAudioSession.sharedInstance()`. Extract a `@MainActor` coordinator:

- Tracks active consumers: `.remoteAudio`, `.pictureInPicture`, `.dictation`.
- When `.dictation` is active: `.playAndRecord`, mode `.measurement`, options `[.defaultToSpeaker, .mixWithOthers]`.
- When `.pictureInPicture` is active (or armed on a live stream): `.playback`, mode `.moviePlayback`, options `[]` (non-mixable — ensures iOS grants PiP eligibility and background execution reliably).
- When only `.remoteAudio` is active (no PiP): `.playback`, mode `.default`, options `[.mixWithOthers]` (preserves existing coexistence with local music while inline).
- Only calls `setActive(false, options: .notifyOthersOnDeactivation)` when the active consumer set becomes empty — never while PiP is running.

### 3. Video decode & sample-buffer hardening

In `Sources/ClientiOS/VideoFrameDecoderView.swift`:
1. **`VideoFrameDecoder.decode(_:)`**:
   - On `decodeStatus == kVTInvalidSessionErr` or `decodeStatus == kVTVideoDecoderMalfunctionErr`:
     - Log the status.
     - Call `teardownSession()` (clears `decompressionSession` and `formatDescription`).
     - Call `requestKeyframeRecovery()` so the host sends an IDR + SPS/PPS and `decode(_:)` immediately creates a fresh `VTDecompressionSession`.
2. **`VideoLayerPresenter.present(_:in:formatDescription:)`**:
   - On iOS 18+, check `layer.sampleBufferRenderer.requiresFlushToResumeDecoding`; if `true`, call `flushRemovingImage(layer)` (or `flush()` without clearing image during PiP if supported) and notify the caller to request a keyframe.
   - Attach a host-clock `CMTimebase` (`CMTimebaseCreateWithSourceClock(..., sourceClock: CMClockGetHostTimeClock(), ...)` at rate `1.0`) to `displayLayer.controlTimebase` on layer creation, and stamp `CMSampleTimingInfo` with `presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock())` alongside `kCMSampleAttachmentKey_DisplayImmediately = true`.

---

## Recommended delivery order

1. **Stage 1 — Core PiP viability & privacy fixes (P0 + P1)**
   - Fix background disconnect gating + post-PiP-close background disconnect in `ClientAppEnvironment`.
   - Fix App Lock + host lock suppression of auto-PiP and add the Settings toggle in `ControlSettingsView`.
   - Fix `VideoFrameDecoder` `kVTInvalidSessionErr` recovery and `VideoLayerPresenter` valid PTS + `requiresFlushToResumeDecoding`.
   - Introduce `SessionAudioPolicy` and decouple `AVAudioSession` activation/deactivation from `ClientAudioRenderer.stop()`.
   - Hoist `RemotePictureInPictureController` to `ControlHomeView`, fix `dismantleUIView` layer-flushing race, and complete all `AVPictureInPictureControllerDelegate` & `AVPictureInPictureSampleBufferPlaybackDelegate` methods (`requiresLinearPlayback`, `restoreUserInterface`, live `CMTimeRange`, working Play/Pause, error logging, `stop()`/`detach()`).
2. **Stage 2 — UX polish, efficiency, and automated tests (P2)**
   - Add the in-app "Streaming in Picture in Picture" placeholder (blocking accidental taps to `MirrorFullscreenGestureView`).
   - Gate the PiP button on support/possibility, unify icon & labels, surface error toast, force `.resizeAspect` while in PiP, and remove dead `modernStreamContent` PiP duplicates.
   - Implement debounced PiP quality step-down + multi-display secondary pause + background thumbnail suppression.
   - Add unit tests for all P0/P1/P2 policy logic.
3. **Stage 3 — Cross-app PiP expansion (P3)**
   - Bring PiP + `UIBackgroundModes: [audio]` to `AppStreamBrowserView` (Vamp Stream + Vamp Control Apps mode).
   - Evaluate `ScreenSharingSessionView` (`AVSampleBufferDisplayLayer` bridge) and macOS `MacClient` floating window / PiP.

---

## Verification checklist (device + automated)

Automated (must pass before shipping Stage 1/2):
- `swift test` (including new PiP policy, background-disconnect gate, App Lock suppression, and `kVTInvalidSessionErr` decoder-recovery tests).
- Build all active targets per `AGENTS.md`: `VampMiniHost`, `iOSRemote`, `VampStream`, `MacClient`.

Physical device matrix (iPhone + iPad + iPhone Duo simulator/hardware; simulator alone cannot verify background WebRTC/VideoToolbox):
1. **Manual PiP → Home Screen → other app → Restore**: live Mac frames continue updating for >60 s in background (including when Mac audio is silent and when audio is muted in Vamp Control); tapping Restore returns smoothly to `MirrorFullscreenStreamView` with touch input working immediately.
2. **Manual PiP → tap X (close) while in background**: session disconnects cleanly on both client and Vamp Sync host; `DailyStreamingUsage` stops incrementing; reopening Vamp Control does not hang in a stale `.receiving` state.
3. **Auto-PiP on swipe-home**: works when enabled and App Lock is off; does NOT trigger when Auto-PiP setting is off or when App Lock is enabled.
4. **App Lock + Host Lock**: locking the Mac mid-PiP immediately closes PiP; App Lock privacy cover never leaks desktop frames.
5. **Foreground PiP**: tapping the background of Vamp Control while PiP floats onscreen does not send clicks to the Mac; tapping "Return to full screen" exits PiP cleanly.
6. **Play/Pause & no skip buttons**: PiP overlay has no ±10s skip controls; Play/Pause freezes/resumes picture and mutes/unmutes audio.
7. **Rotation, Fill Screen, Display Switch, iPhone Duo fold**: entering PiP from Fill Screen shows uncropped desktop; switching Mac monitors resizes PiP aspect ratio without black freeze; folding/unfolding Duo during active PiP keeps frames live.
8. **Network handoff & background lock/unlock**: locking iPhone screen and unlocking, or switching Wi-Fi ↔ Tailscale cellular, recovers `VTDecompressionSession` cleanly without a permanent freeze.
9. **Free-tier usage cap (App Store build)**: letting the 15-minute cap expire while in background PiP cleanly terminates both the session and the PiP window.

---

## Implementation follow-through

Implemented all three stages (P0, P1, P2, and P3) on 2026-12-03:

- **Background survival & disconnect gating (P0)**: Added `PictureInPictureBackgroundPolicy` and wired `ClientAppEnvironment` to keep `.receiving` sessions alive while PiP is active/starting (plus a 1.5 s grace window when auto-PiP from inline is armed) and disconnect immediately via `handlePictureInPictureDidStop()` if PiP closes while the app remains in the background. Mid-handshake phases still tear down immediately.
- **App Lock & host lock privacy guard (P0)**: Added `PictureInPictureAutoStartPolicy`, bound `canStartPictureInPictureAutomaticallyFromInline` dynamically, stopped PiP immediately on App Lock or host lock, and added an **Auto Picture in Picture** toggle in `ControlSettingsView` (disabled while App Lock is enabled).
- **VideoToolbox & display-layer hardening (P1)**: Handled `kVTInvalidSessionErr` and `kVTVideoDecoderMalfunctionErr` in `VideoFrameDecoder.decode(_:)` via teardown + keyframe recovery; attached a host-clock `CMTimebase` and monotonic host-clock PTS in `VideoLayerPresenter.present`; added iOS 18 `requiresFlushToResumeDecoding` recovery.
- **Shared `AVAudioSession` policy (P1)**: Added `SessionAudioPolicy` shared across `ClientAudioRenderer`, `RemotePictureInPictureController`, and `VoiceDictationService` so PiP acquires non-mixable `.playback` / `.moviePlayback` and `ClientAudioRenderer.stop()` never deactivates audio while PiP is running.
- **Hoisted PiP controller & complete AVKit contract (P1)**: Hoisted `RemotePictureInPictureController` to `ControlHomeView` and `VampStreamRootView`, preserved dismantled `VideoDisplayUIView` + `framePublisher` subscriptions across fold/rotation/minimize while PiP owns the layer, set `requiresLinearPlayback = true`, switched playback time range to `.negativeInfinity ... .positiveInfinity`, wired `restoreUserInterfaceForPictureInPictureStopWithCompletionHandler`, wired real Play/Pause freeze + audio mute + `invalidatePlaybackState()`, logged failures + surfaced error toasts, forced `.resizeAspect` while in PiP, and added explicit `stop()`/`detach()` teardown.
- **In-app UX & efficiency (P2)**: Added the Apple-HIG `"Streaming in Picture in Picture"` placeholder (blocking accidental taps to `MirrorFullscreenGestureView` / `AppStreamGestureView` / `TrackpadSurfaceView`), gated PiP actions on `isSupported` / `isPossible`, promoted PiP in `MirrorScreen`'s `More` menu with unified `"pip.enter"` / `"pip.exit"` icons and copy, added debounced (2.5 s) temporary `.performance` quality override via `ClientSessionCoordinator.setTemporaryQualityOverride`, paused secondary multi-display decoders during PiP, and skipped background thumbnail renders in `ControlHomeView`.
- **Cross-app PiP parity (P3)**: Added `UIBackgroundModes: [audio]` to `vampstream-project.yml` and `Sources/VampStream/VampStream-Info.plist`, wired PiP into `AppStreamBrowserView` (Vamp Stream & Control Apps mode) and `BeetCodeRemoteView`, upgraded `ScreenSharingCanvasView` in `ScreenSharingSessionView` to a pooled `CVPixelBuffer` + `AVSampleBufferDisplayLayer` bridge with full PiP support, and added **Float Window on Top** (`⌃⌘P`, `.floating` + `.canJoinAllSpaces`) across Vamp Control macOS (`MacClientApp`, `MacShellView`, `MacRemoteSessionView`).
- **Automated verification**:
  - Added 12 regression tests in `Tests/RemoteDesktopToolTests/PictureInPicturePolicyTests.swift`.
  - `swift test`: 823 tests, 0 failures.
  - `MacClient` Debug tests (`xcodebuild -project MacClient.xcodeproj -scheme MacClient test`): 44 tests, 0 failures.
  - Release builds succeeded for all four active targets: `iOSRemote` (`generic/platform=iOS`), `VampStream` (`generic/platform=iOS`), `MacClient` (`macOS`), and `VampMiniHost` (`macOS`).
  - Physical iOS/iPadOS/iPhone Duo live-device verification from the checklist above remains to be run on hardware.
