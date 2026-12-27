# Handoff: Xcode Verification & Release Smoke Test for Re-Enabled QUIC + Binary Framing

**Repo:** `/Users/m/Desktop/New project 2` (base commit `f69efbe`, uncommitted changes in working tree)
**Date:** 2026-12-27
**Why handing off:** All QUIC transport root causes, binary framing wiring, VampVision auth/keepalive fixes, capability re-enablement, and XcodeGen regenerations are complete and verified via live loopback on `127.0.0.1`. The prior agent's sandbox only had `/Library/Developer/CommandLineTools` (no `Xcode.app`), so full `swift test` (`SwiftUIMacros` / `SharedUI`), `xcodebuild` app/visionOS builds, and 2-device smoke tests could not run there.

---

## 1. What Was Completed & Already Verified

### A. QUIC Transport Fixes (`Sources/TransportWebRTC/`)
1. **`NWConnectionGroup.setReceiveHandler` registered before `group.start(queue:)`** on both host and client groups (previously omitted, causing `NWConnectionGroup` to stay stuck in `.setup`/`.connecting` forever). Removed stream-level `direction = .bidirectional` from tunnel-level `NWProtocolQUIC.Options`.
2. **Ephemeral TLS 1.3 cert + SHA-256 pinning (`Sources/TransportWebRTC/QUICEphemeralIdentity.swift`, new):**
   - Pure-Swift `CryptoKit` + `CommonCrypto` + `SecPKCS12Import` in-memory ECDSA P-256 self-signed X.509 v3 certificate & `sec_identity_t` (guarded with `#if os(macOS)` + `if #available(macOS 15.0, *)` for `kSecImportToMemoryOnly`).
   - `QUICSessionDescriptor` carries `serverCertificateSHA256: String?`; `QUICPeerConnection.makeQUICClientParameters` enforces fail-closed leaf SHA-256 pin verification. `allowZeroRTT` defaults to `false`.
3. **Mandatory TCP fallback (`Sources/TransportWebRTC/QUICPeerConnectionProvider.swift`):**
   - `QUICPeerConnection.createAnswer()` starts both the QUIC UDP listener (`quicPort`) and a standby `LANPeerConnection` TCP listener (`dataPort`).
   - Client arms `quicConnectTimeout` (default `3.0s`) and transparently falls back to `dataPort` on timeout or `.failed`.
   - Added `ClientTCPFallbackDelegate` so TCP fallback callbacks forward through `self` (`QUICPeerConnection`) instead of being dropped by `WebRTCSessionManager.isCurrentPeerConnection(_:)`.
4. **Deferred channel-open & state fix:**
   - Deferred client `didOpenDataChannel` until QUIC reaches `.ready`.
   - Fixed `Sources/TransportWebRTC/WebRTCSessionManager.swift` (~line 1167) to report `channel.readyState` instead of hardcoded `.open`.

### B. QUIC + Binary Framing Re-Enabled Across Suite
- `Sources/HostApp/HostAppEnvironment.swift`: `QUICPeerConnectionProvider(fallbackProvider: LANPeerConnectionProvider())` with `useFixedDataPort = true`.
- `Sources/ClientiOS/ClientAppEnvironment.swift`: `QUICPeerConnectionProvider(fallbackProvider: LANPeerConnectionProvider())` with `preferQUIC = true`.
- `MacClient/Sources/MacClientEnvironmentFactory.swift`: `QUICPeerConnectionProvider(fallbackProvider: LANPeerConnectionProvider())` with `preferQUIC = true`.
- `Sources/SharedModels/HostCapabilities.swift`: Re-added `.supportsBinaryFraming` and `.supportsQUICTransport` to `HostCapabilityFlags.currentClient(isMacClient:)`.
- `Sources/HostApp/HostProductMode.swift`: Re-added `.supportsBinaryFraming` and `.supportsQUICTransport` to `.mini` `advertisedCapabilities`.
- `Sources/HostApp/HostSessionCoordinator.swift`: Re-added both flags to `fullHostCapabilityFlags` and restored `usesBinaryHotPathFraming` + `preferQUICTransport` negotiation (gated on `!sessionToken.isLegacyPlaintext`).
- `Tests/RemoteDesktopToolTests/HostProductModeMiniCapabilitiesTests.swift`: Flipped assertions back to `XCTAssertTrue` for `.supportsBinaryFraming` and `.supportsQUICTransport`.
- `Tests/RemoteDesktopToolTests/QUICAndBinaryFramingTests.swift` *(new)*: 4 live loopback XCTest cases covering QUIC handshake + control/video, UDP-blocked TCP fallback, tampered cert pin fail-closed, and binary hot-path framing (`0x04`/`0x05`/`0x06`) + JSON fallback.

### C. Other Audited & Fixed Areas
- **`Sources/VampVision/VampVisionSessionStore.swift`:** Added `startDataChannelStateObserver` to send `ControlChannelAuthMessage` (`controlAuth`) + `refreshApplicationList()` on `.open`, a 5 s keepalive ping loop (prevents host 30 s liveness watchdog disconnects), and inbound `ping` → `pong` reply.
- **`vamp-sync-linux/`:** Audited Wayland portal + desktop-resize changes; `go vet ./...` and `go test -race -count=1 ./...` passed (`ok vamp-sync-linux 1.524s`).
- **XcodeGen:** Regenerated `RemoteDesktopToolApps.xcodeproj`, `VampVision.xcodeproj`, `MacClient.xcodeproj`, and `VampStream.xcodeproj`.

### D. Checks Already Passed (CommandLineTools)
- `swift build --target <Target>` passed for all 10 non-`SharedUI` targets: `SharedModels`, `SharedProtocol`, `SharedUtilities`, `TransportWebRTC`, `Discovery`, `Diagnostics`, `EncodeEngine`, `InputControl`, `Permissions`, `CaptureEngine`.
- Live loopback runner on `127.0.0.1` passed all 4 E2E checks:
  1. `HostCapabilityFlags.currentClient` (Mac + iOS) advertises & negotiates `.supportsQUICTransport` + `.supportsBinaryFraming`.
  2. Live QUIC + `AuthV2` + binary framing (`0x04` audio, `0x05` input) + `VideoFrameData` keyframe.
  3. Unreachable QUIC UDP (`quicPort = 1`) falls back cleanly to TCP `dataPort` and passes `PingMessage`.
  4. Tampered `serverCertificateSHA256` with no TCP fallback fails closed (`connectionState == .failed`, `dataChannelState != .open`).

---

## 2. Working Tree Hygiene (Important)

Do **not** revert or overwrite these pre-existing uncommitted files from before this pass:
- `MacClient/Sources/MacAssistantRemoteView.swift`
- `MacClient/Sources/MacBrand.swift`
- `MacClient/Sources/MacRemoteSessionView.swift`
- `MacClient/Sources/MacScreenSharingView.swift`
- `MacClient/Sources/MacSessionControls.swift`
- `MacClient/Sources/MacSessionUXPreview.swift`
- `Sources/HostApp/VampMiniHostApp.swift`
- Untracked `.hermes-backups/`, `.hermes-tf85/`

---

## 3. Next Steps for the Xcode-Enabled Agent

1. **Run full SwiftPM test suite** (now that `Xcode.app` / `SwiftUIMacros` is available):
   ```bash
   cd "/Users/m/Desktop/New project 2"
   swift test
   ```
   Confirm `QUICAndBinaryFramingTests` (4 tests), `HostProductModeMiniCapabilitiesTests`, `CapabilityNegotiationTests`, and all existing tests pass with 0 failures.

2. **Verify `xcodebuild` builds across all platforms/schemes** (use unique `-derivedDataPath` and keep an eye on free disk space per `HANDOFF-QUIC.md` §4):
   - **Vamp Sync (macOS host):** build `RemoteDesktopToolApps.xcodeproj` host scheme (confirm `HostAppEnvironment.swift`, `HostSessionCoordinator.swift`, `HostProductMode.swift` compile cleanly).
   - **Vamp Control macOS:** build `MacClient.xcodeproj` (confirm `MacClientEnvironmentFactory.swift` compiles cleanly).
   - **Vamp Control iOS & Vamp Stream iOS:** build iOS schemes from `RemoteDesktopToolApps.xcodeproj` and `VampStream.xcodeproj` (confirm `QUICEphemeralIdentity.swift` compiles cleanly on iOS SDK where `#if os(macOS)` is false and `ClientAppEnvironment.swift` compiles cleanly).
   - **Vamp Vision (visionOS Simulator):**
     ```bash
     xcodebuild -project VampVision.xcodeproj -scheme VampVision \
       -destination 'generic/platform=visionOS Simulator' \
       -configuration Debug CODE_SIGNING_ALLOWED=NO build
     ```
     (Verifies the new `controlAuth` + keepalive ping additions in `VampVisionSessionStore.swift`.)

3. **Real-device / live smoke test before shipping:**
   - Connect **Vamp Control macOS** and **Vamp Control iOS** (plus **Vamp Stream iOS**) to **Vamp Sync** over LAN and Tailscale (`tailscale+lan`).
   - Verify:
     - First video frame arrives immediately (no `state=connecting` / `No video frame after 5s` regression).
     - Negotiated capabilities show `quic` and `binaryFraming` in session diagnostics.
     - Audio, pointer/keyboard input, and file transfer work over binary framing.
     - Blocking UDP (or testing against an older TCP-only peer) falls back to TCP cleanly.

4. **If all checks pass & user asks to release:**
   - Bump versions in `project.yml`, `macclient-core-project.yml`, `vampstream-project.yml`, `vampvision-project.yml`, re-run `xcodegen`, and follow the release/notarization/Sparkle/ASC pipeline in `HANDOFF-QUIC.md` §4.
