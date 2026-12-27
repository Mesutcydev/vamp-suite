# Handoff: verify the Vamp suite release and finish the QUIC transport

**Repo:** `/Users/m/Desktop/New project 2` (remote `Mesutcydev/vamp-suite`)
**Branches:** `main` and `vamp-sync-menu-redesign` are in sync at the hotfix tip (see `git log -1`).
**Read first:** `AGENTS.md`, then this file. Old handoff notes in the git history are superseded.

## 1. What is shipped right now (all verified)

Release round closed, then a transport regression was found in the field and hotfixed:

| Product | Hotfix version (build) | Channels |
|---|---|---|
| Vamp Sync (macOS host) | **4.0.7 (104)** | notarized DMG+ZIP, signed Sparkle feed (`https://mesut.uk/appcast.xml`), GitHub release `vamp-sync-4.0.7-build-104`, App Store Connect build `VALID`, installed here at `/Applications/Vamp Sync.app` |
| Vamp Control macOS | **2.1.5 (85)** | notarized website DMG+ZIP, signed Sparkle feed (`https://thevamp.app/control/appcast.xml`), GitHub release `vamp-control-macos-2.1.5-build-85`, ASC build `VALID`, installed here at `/Applications/Vamp Control macOS.app`; new App Store version record blocked while 2.1.3 is `WAITING_FOR_REVIEW` |
| Vamp Control iOS | **4.1.6 (97)** | unsigned IPA GitHub release `vamp-control-ios-4.1.6-build-97`, ASC build `VALID` / `IN_BETA_TESTING`, TestFlight What-to-Test attached; App Store version **4.1.6** created (`PREPARE_FOR_SUBMISSION`) with build 97 attached and localized What's New updated (6 locales) |
| Vamp Stream iOS | **1.0 (19)** | unsigned IPA GitHub release `vamp-stream-1.0-build-19`, ASC build `VALID` / `READY_FOR_BETA_TESTING` |
| Vamp Vision | 1.0.0 (2) | visionOS Simulator build verified |

- The 4.0.6/4.1.5/2.1.4/1.0.18 round contains the roadmap features (LTR loss recovery, RFB Screen AI, macOS PiP, laser pointer, agent diffs + Show on Mac, virtual display profiles, Wayland portal, Vision signed key exchange + input, Noise IK primitive, etc.).
- **The 4.0.6 round broke video on every client** and was hotfixed in 4.0.7 / 4.1.6 / 2.1.5 / 1.0.19 by disabling two premature transport changes (see §2). The 4.0.6 artifacts are still on GitHub/ASC as historical builds — do not point anyone at them.
- Docs/site: `docs/release.json` resolves 4.0.7 / 2.1.5 / 4.1.6; `docs/sync/appcast.xml` + `docs/control/appcast.xml` are file-signed with Sparkle and verify (`python3 scripts/verify-appcast-signatures.py`); `docs/apps.json` has hotfix versions + news; `https://mesut.uk/appcast.xml` serves 104.
- Note: `python3 scripts/verify-pages-links.py --site-dir docs` reports 14 pre-existing errors on the Assistant/Companion pages; those are unrelated and existed before this round.

## 2. The regression and the current transport state

### Symptom (support bundles from 2026-12-27)
- Host: phases reach `streaming`, capture `running`, pipeline `started`, but `framesSent = 0`, `encodeErrors = 0`.
- Client (macOS 2.1.4, iOS also affected): `dataChannel → connecting`, `videoChannel → open` at negotiation, then
  `No video frame after 5s: stream socket not connected (state=connecting)` and after 15 s `No video within 15s`.
- Root cause: 4.0.6 advertised `.supportsQUICTransport` and `.supportsBinaryFraming`, switched host/clients to
  `QUICPeerConnectionProvider` (`preferQUIC = true`), and forced binary framing on. The client `NWConnectionGroup`
  stayed in `.connecting`; QUIC never became `.ready`, so no video flowed. Binary framing was enabled in the same
  pass but has never been validated live either.

### How it is disabled right now (keep it this way until §4 passes)
- `Sources/SharedModels/HostCapabilities.swift` — `HostCapabilityFlags.currentClient(isMacClient:)` does **not**
  include `.supportsQUICTransport` or `.supportsBinaryFraming`.
- `Sources/HostApp/HostProductMode.swift` (`.mini`) and `Sources/HostApp/HostSessionCoordinator.swift`
  (`currentHostCapabilities`) do not advertise either flag.
- `Sources/HostApp/HostSessionCoordinator.swift` offer handling (~line 947) forces
  `usesBinaryHotPathFraming = false` and `preferQUICTransport = false`.
- `Sources/HostApp/HostAppEnvironment.swift`, `Sources/ClientiOS/ClientAppEnvironment.swift`,
  `MacClient/Sources/MacClientEnvironmentFactory.swift` all construct `LANPeerConnectionProvider()` again
  (the `any PeerConnectionProviding` plumbing is retained).
- `Tests/RemoteDesktopToolTests/HostProductModeMiniCapabilitiesTests.swift` asserts both flags are absent.
- `swift test`: **912 tests, 0 failures** at this tip. `vamp-sync-linux`: `go vet` + `go test -race` clean.

## 3. The QUIC code that still needs finishing

### Files
- `Sources/TransportWebRTC/QUICPeerConnectionProvider.swift`
  - `QUICSessionDescriptor` (JSON in SDP; fields `dataPort`, `quicPort`, `transportProtocol`, `channels`,
    `channelTags`, `supportsDatagrams`, `supportsZeroRTT`, `alpn = "vamp-wire-v2"`).
  - `QUICPeerConnectionProvider`: opt-in `preferQUIC` (default false), `fixedQUICPort`, `localIdentity`,
    `makeQUICParameters` (TLS 1.3 minimum, PSK `vamp-quic-v2` + session token, peer auth required,
    0-RTT/resumption), `createAnswer()` starts an `NWListener` on an ephemeral UDP port, `setRemoteDescription`
    for answers connects a `NWConnectionGroup` (or falls back to `LANPeerConnection` if the answer is a TCP
    descriptor).
  - `QUICPeerConnection`: `NWConnectionGroup` + `NWMultiplexGroup`, independent streams/datagrams, channel tag
    framing `[tag][BE32 length][payload]`, `activateTCPFallback`.
- `Sources/TransportWebRTC/WebRTCSessionManaging.swift` + `WebRTCSessionManager.swift`
  - `preferQUICTransport` forwards to `QUICPeerConnectionProvider.preferQUIC`.
  - `usesBinaryHotPathFraming` gates `BinaryHotPathTransporting` sends for audio / input / file chunks
    (see `DataChannelMessages.swift:997` and `WebRTCSessionManager` ~480–600).
  - `LANTransportSecurityConfigurable.configureTransportSecurity(sessionTokenHex:)` is forwarded to the
    provider and active peer connection; `RemoteHostConfigurable.setRemoteHost` was added for the provider.
- `Sources/TransportWebRTC/NoiseIKHandshake.swift` + `Tests/RemoteDesktopToolTests/NoiseIKHandshakeTests.swift`
  — real `Noise_IK_25519_ChaChaPoly_SHA256` handshake (initiator/responder states, payloads, directional split
  keys, handshake hash) with 4 negative/positive tests. **Not wired into any transport yet**; QUIC currently uses
  TLS 1.3 PSK (`localIdentity` hook exists but no cert provisioning).
- Factories hub: `ClientSessionCoordinator.connect` calls `setRemoteHost` on the provider; offers are prepared
  around `ClientSessionCoordinator.swift` ~840–900, host offers handled in `HostSessionCoordinator.swift`
  ~890–1010. Client sets `usesBinaryHotPathFraming` from `ready.negotiatedCapabilities` at
  `ClientSessionCoordinator.swift:1650`.

### Strong suspects for why QUIC stayed `.connecting` (not yet diagnosed)
1. **`createAnswer()` sends `dataPort: nil` in the QUIC descriptor.** Client `QUICPeerConnection.setRemoteDescription`
   only falls back to TCP when it receives a `LANSessionDescriptor` with `dataPort`; a QUIC answer carries no TCP
   port, so when the QUIC group never reaches `.ready` there is no fallback at all. The provider should include the
   host's fixed TCP `dataPort` (9472) in the QUIC descriptor and activate TCP fallback after a short timeout
   (e.g. 2–3 s) or on `.failed`.
2. **Channels are reported open before the QUIC group is ready.** `QUICPeerConnection.setRemoteDescription` calls
   `peerConnection(_:didOpenDataChannel:)` for every channel immediately after parsing the answer, and
   `onGroupEstablished` reports them open again. The host therefore starts the streaming pipeline / client sends
   `streamRequest` while the connection is still `.connecting`. Defer channel-open callbacks and media until
   `.ready` (or explicitly signal "negotiating" vs "transport open").
3. **PSK/TLS handshake setup.** Check `sec_protocol_options_add_pre_shared_key` usage (token hex -> 32 bytes,
   identity `vamp-quic-v2`) on both `NWListener` and client `NWEndpoint`; verify the host has the same session token
   at listener creation time (it is set at `HostSessionCoordinator.swift:943` before `createAnswer` should run —
   confirm ordering, and that `configureTransportSecurity` reaches the QUIC provider, not only the TCP fallback).
4. **Ephemeral UDP port / network path.** The listener binds an ephemeral UDP port; the advertised `quicPort` must be
   reachable from the client over LAN and Tailscale (`connectionMode = tailscale+lan`). Check whether the client
   receives the host's QUIC answer (add log) and whether `NWConnectionGroup` ever leaves `.connecting`; a fixed UDP
   port + firewall prompt may be needed.
5. **0-RTT / TLS ticket options** (`supportsZeroRTT`, resumption enabled) may interact badly with PSK-only identity;
   try `allowZeroRTT = false` first.

### Checklist before re-enabling QUIC / binary framing
- [ ] Add temporary logs (state transitions, listener port, answer descriptor transport/quicPort/dataPort, token
      presence only) and reproduce on one Mac host + one macOS client over LAN. Inspect `NWConnectionGroup` error
      on `.failed`.
- [ ] Fix §3 suspects (dataPort + timeout TCP fallback is mandatory; defer channel-open callbacks until `.ready`).
- [ ] Add a live loopback/unit integration test (host + client `QUICPeerConnectionProvider` on 127.0.0.1, or a
      scripted two-process test) proving the group reaches `.ready` and a control envelope + video frame crosses
      before advertising the capability.
- [ ] Test binary framing separately (`usesBinaryHotPathFraming`) for audio/input/fileChunk with both sides
      negotiated; keep JSON fallback for old peers.
- [ ] Only then re-add `.supportsQUICTransport` / `.supportsBinaryFraming` to `currentClient`, host
      `advertisedCapabilities` (`.mini`/full) and `currentHostCapabilities`, re-enable `preferQUICTransport` /
      `usesBinaryHotPathFraming` in the factories and coordinator, regenerate projects, run `swift test` + build
      host/mac/iOS/Stream/VampVision, and do a real device round-trip test (macOS + iOS) watching for the
      `state=connecting` symptom.
- [ ] Never advertise a capability on one side only; `HostCapabilityFlags(stableNames:)` round-trip tests must stay
      green (`CapabilityNegotiationTests`).
- [ ] Optional follow-up: wire `NoiseIKHandshake` (or provision `sec_identity_t` mTLS 1.3) instead of leaving it as
      a standalone primitive. Keep the existing pairing/replay/session-ID guarantees (`AGENTS.md`).

## 4. Release / update map (for the next build)

Versions live in specs: `project.yml` (VampSyncBase `MARKETING_VERSION`/`CURRENT_PROJECT_VERSION`, iOSRemoteApp and
iOSRemoteLiveActivityExtension in lockstep), `macclient-core-project.yml` (MacClientApp), `vampstream-project.yml`
(VampStream; make sure App Store profile is `App Stream App Store`), `vampvision-project.yml`. Bump, run `xcodegen`
for every spec that changed, and ship in this order:

1. `swift test`; build target app schemes (Debug or Release) with unique `-derivedDataPath`; clean
   `~/Library/Developer/Xcode/DerivedData` and `.packaging-*`/`.build` first — disk is tight (≈10 GB free).
2. Website macOS (notarized + Sparkle):
   - Sync: `VAMP_NOTARY_KEY=~/.appstoreconnect/private_keys/AuthKey_K5DU2QVCV8.p8 VAMP_NOTARY_KEY_ID=K5DU2QVCV8
     VAMP_NOTARY_ISSUER=5ddc2a8a-c374-4f06-b9bd-916f198652be VAMP_SYNC_SPARKLE_ACCOUNT=ed25519
     scripts/release-vamp-sync.sh --identity CDFFA454DB07DF69115D8C54F1E81210E9C405E3 --team PUH4GMFV56 --allow-dirty`
   - Control macOS: `scripts/release-control-macos-website.sh --identity CDFFA454DB07DF69115D8C54F1E81210E9C405E3
     --team PUH4GMFV56 --allow-dirty` (notary env as above; Sparkle account default `vamp-sync`).
   - Insert ONLY the new `<item>` from `dist/*/sparkle/appcast.xml` into `docs/sync/appcast.xml` /
     `docs/control/appcast.xml`, then re-sign the whole file with
     `.derived-vampsync-sparkle/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update --account ed25519 docs/sync/appcast.xml`
     (Control: `--account vamp-sync`). `python3 scripts/verify-appcast-signatures.py` must say “signature verifies”.
   - Push the new `docs/sync/appcast.xml` to `/tmp/mesut-uk/appcast.xml` (fresh clone of `Cesur2000/website`) and push
     main; Cloudflare Workers Builds deploys it. Verify `curl -s https://mesut.uk/appcast.xml | grep sparkle:version`.
3. iOS/Stream website IPAs: `scripts/package-vamp-control-ios.sh --clean --allow-dirty`,
   `scripts/package-vamp-stream-ios.sh --clean --allow-dirty`.
4. GitHub releases (non-prerelease, assets glob, notes = What's New):
   `gh release create vamp-sync-<ver>-build-<n> dist/VampStreamHost/VampSync-macOS-<ver>-build-<n>-notarized.*`,
   same for `vamp-control-macos-*`, `vamp-control-ios-*`, `vamp-stream-*`. Then
   `GITHUB_TOKEN=$(gh auth token) python3 scripts/generate-pages-release.py --site-dir docs`, update
   `docs/apps.json` versions/news (mirror older entries), commit, fast-forward `main`, push (Pages workflow deploys).
5. App Store Connect (all store bundles must pass `python3 scripts/verify-vamp-store-bundle.py <sync|control|stream|control-ios> <app> --channel app-store --require-distribution-profile` before upload):
   - Control iOS TestFlight: `xcodegen generate --spec project.yml`, archive `iOSRemoteTestFlight` config `TestFlight`
     with `DEVELOPMENT_TEAM=PUH4GMFV56` + API key auth, export with
     `dist/AppStore/ExportOptions-Control-iOS-*.plist` (manual profiles `Vamp Control App Store` +
     `Vamp Control Live Activity App Store`), then
     `asc builds upload --app 6762654508 --ipa <ipa> --version <ver> --build-number <n> --test-notes "<What's New>" --locale en-US`.
   - App Store version records: `asc versions create --app <id> --version <ver> --platform IOS|MAC_OS --build-id <id> --copy-metadata-from <prev> --if-exists update`,
     then set localizations with `asc localizations update --id <locID> --whats-new "<text>"`. macOS apps cannot create a
     new version while the previous one is `WAITING_FOR_REVIEW` (4.0.5 / 2.1.3 were pending at handoff) — do not
     cancel/replace them without the user's explicit approval.
   - Profiles pinned in specs: mac App Store targets are manual signing with `App Sync Mac App Store 2026-12-27`
     (project.yml) and `Vamp Control Mac App Store 2026-10-23` (macclient-appstore-project.yml); installer cert
     `3rd Party Mac Developer Installer: MESUT CAN YAGCI (PUH4GMFV56)`. If the Sync profile expires/lacks Declared Age
     Range, recreate via `asc profiles create ... --bundle KS5P5V98LL --certificate GBCR326X75` (bundle resource id).
   - Upload mac store builds with `asc builds upload --app <id> --pkg <pkg> --version <ver> --build-number <n>`
     (Sync app 6762657715, Control macOS 6778921377, Control iOS 6762654508, Stream 6819316114). Verify `processingState=VALID`
     and `usesNonExemptEncryption=false`.
6. Tag the release commit (`vamp-sync-<ver>-build-<n>`, etc.), push branch + tags, and keep `main` in sync.

## 5. Open items beyond QUIC (be honest with the user)
- `ClientCore` is still not split into a standalone SwiftPM module; VampVision consumes the shared SPM products
  directly and carries its own `VampVisionSessionStore`.
- `NoiseIKHandshake` is tested but not wired into the transport auth path; QUIC TLS currently uses PSK + TLS 1.3.
- Linux host: Wayland portal is async and X11-free for capture only; Wayland input/app-window streaming remain
  X11-only.
- macOS App Store version records for Sync 4.0.7 and Control macOS 2.1.5 are pending the in-flight 4.0.5 / 2.1.3
  reviews; hotfix builds are already uploaded to ASC/TestFlight.
- Stream/Control macOS TestFlight builds are `VALID` but `READY_FOR_BETA_TESTING` (no internal beta group assigned,
  matching prior Stream builds); only Control iOS + Sync macOS auto-assigned to internal testing.

## 6. Quick reference
- Current tip: see `git log -1` on `main`; hotfix release tags `vamp-sync-4.0.7-build-104`,
  `vamp-control-macos-2.1.5-build-85`, `vamp-control-ios-4.1.6-build-97`, `vamp-stream-1.0-build-19`.
- Live checks: `curl -s https://thevamp.app/release.json`, `curl -s https://mesut.uk/appcast.xml | grep sparkle:version`,
  `curl -s https://thevamp.app/control/appcast.xml | grep sparkle:version`,
  `gh release list -R Mesutcydev/vamp-suite -L 8`.
- Store bundle verifier: `scripts/verify-vamp-store-bundle.py {sync,stream,control,control-ios} <app> --channel {app-store,testflight} --require-distribution-profile`.
- App Store IDs: Control iOS `6762654508`, Vamp Sync `6762657715`, Control macOS `6778921377`, App Stream `6819316114`.
- This Mac (`Mac M4`) has Vamp Sync 4.0.7 (104) and Vamp Control macOS 2.1.5 (85) installed in /Applications as of
  2026-12-27; keep only one host running at a time (`AGENTS.md`).
