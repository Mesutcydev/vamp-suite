# Release process

Vamp releases are built from a clean, committed source tree. The website iOS
IPAs are unsigned and must be re-signed by the installer's sideloading tool.
Active products are **Vamp Sync** (macOS host, scheme `VampMiniHost`),
**Vamp Control** (macOS and iOS/iPadOS), and **Vamp Stream** (focused
iOS/iPadOS app-window client). `Vamp Host`, `Vamp Terminal Host`, and
`Vamp Terminal` are discontinued and kept only for historical compatibility and
shared-source verification — do not package or distribute them. Vamp Assistant
and Vamp Companion remain separate compatibility endpoints on ports 9575 and
9675.

## Prepare

1. Update `CHANGELOG.md`, versions, documentation, and dependency locks.
2. Run `swift test`.
3. Build `VampMiniHost` from `RemoteDesktopToolApps.xcodeproj` and `MacClient` from `MacClient.xcodeproj` with signing disabled.
4. Build `iOSRemote` from `RemoteDesktopToolApps.xcodeproj` and `VampStream` from `VampStream.xcodeproj` for a generic iOS device with signing disabled.
5. Run `swift test --parallel` and the Linux host tests (`go test -race ./... && go vet ./...` in `vamp-sync-linux/`).
6. Review `git diff`, secret scanning results, dependency notices, and the provenance
   attestation in `PROVENANCE.md`.
7. Commit and tag the exact release source as `vX.Y.Z`.

## Package

From the clean tagged commit:

```bash
scripts/package-vamp-control-ios.sh --clean
scripts/package-vamp-control-macos.sh --clean
scripts/package-vamp-stream-ios.sh --clean
scripts/package-vamp-mini-host.sh --clean
```

The packaging scripts:

- build unsigned arm64 device IPAs for Vamp Control iOS and Vamp Stream;
- build and ad-hoc sign the Vamp Sync and Vamp Control macOS DMGs/ZIPs;
- create SHA-256 checksum files;
- record the source commit and tree state in JSON manifests; and
- generate CycloneDX SBOMs.

The iOS scripts create unsigned, arm64 IPAs for a sideload tool to re-sign.
Their app bundles contain no provisioning profile or code signature; Local
Network access is declared through `Info.plist` because the Bonjour discovery
contract does not require a team-managed entitlement. The macOS scripts create
ad-hoc signed artifacts for local distribution. All scripts create checksums,
source manifests, and CycloneDX SBOMs, and refuse a dirty tree unless
`--allow-dirty` is explicitly used for development.

Packaging with `--release` refuses a dirty tree, a missing commit, or a version that
does not match the `vX.Y.Z` tag.

Store archives use `scripts/archive-vamp-app-store.sh` with `--team` (and
optional `--distribution-profile` / `--live-activity-profile`) supplied at
build time — never hard-code a team ID or profile in public specs.

## Verify

Verify both macOS app bundles with `codesign --verify --deep --strict` when signed,
then test launch, pairing, Tailscale access, terminal tabs, clipboard, Safari
control, agent handoff, and uninstall on supported macOS versions.

Compare every artifact with its `.sha256` file. Inspect its `.manifest.json` and
`.sbom.cdx.json`; the source commit must match the release tag.

## Publish

Commit the website diff and publish `docs/` through the GitHub Pages workflow. Create
a GitHub release from the same tag and attach the IPA, checksum, manifest, and SBOM.
Never upload private code-signing keys.

## Future Developer ID channel

If an eligible Apple Developer account becomes available, add a separate documented
Developer ID and notarization pipeline. Do not mark artifacts as notarized unless
`spctl` and Apple notarization evidence verify that exact artifact.
