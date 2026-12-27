#!/usr/bin/env bash
# Build, notarize, and package the website edition of Vamp Control for macOS.
# Same shape as release-vamp-sync.sh: Developer ID archive, export, notarize, staple,
# DMG (notarized and stapled), and an EdDSA-signed Sparkle feed.
#
#   scripts/release-control-macos-website.sh --identity <SHA-1> --team <TEAM_ID> \
#     [--allow-dirty]   (notarizes with VAMP_NOTARY_KEY / VAMP_NOTARY_KEY_ID / VAMP_NOTARY_ISSUER)
#
# Local artifacts only: nothing is uploaded, tagged, or published.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${VAMP_CONTROL_RELEASE_WORK_DIR:-$ROOT/.packaging-control-macos}"
OUTPUT="$ROOT/dist/VampControlMac"
IDENTITY="${VAMP_CONTROL_SIGN_IDENTITY:-}"
TEAM="${VAMP_CONTROL_TEAM_ID:-}"
NOTARY_KEY="${VAMP_NOTARY_KEY:-}"
NOTARY_KEY_ID="${VAMP_NOTARY_KEY_ID:-}"
NOTARY_ISSUER="${VAMP_NOTARY_ISSUER:-}"
ARCHS="${VAMP_CONTROL_ARCHS:-arm64 x86_64}"
ACCOUNT="${VAMP_CONTROL_SPARKLE_ACCOUNT:-vamp-sync}"
DOWNLOAD_PREFIX=""
ALLOW_DIRTY=0

usage() {
  cat <<'EOF'
Usage: scripts/release-control-macos-website.sh [options]

  --identity <SHA-1 or name>  Developer ID Application identity (or VAMP_CONTROL_SIGN_IDENTITY)
  --team <team-id>            Developer team (or VAMP_CONTROL_TEAM_ID)
  --notary-key <path>         App Store Connect API key (.p8) for notarytool (or VAMP_NOTARY_KEY)
  --notary-key-id <id>        Key ID for that key (or VAMP_NOTARY_KEY_ID)
  --notary-issuer <uuid>      Issuer ID (or VAMP_NOTARY_ISSUER)
  --download-prefix <HTTPS>   Published asset URL prefix (defaults to the versioned GitHub release)
  --output-dir <path>         Artifact directory (default: dist/VampControlMac)
  --archs <value>             Xcode ARCHS (default: "arm64 x86_64")
  --allow-dirty               Permit a local build from uncommitted sources
  --help                      Show help
EOF
}
log() { printf '[control-macos-release] %s\n' "$*" >&2; }
fail() { log "error: $*"; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --identity|--team|--notary-key|--notary-key-id|--notary-issuer|--download-prefix|--output-dir|--archs)
      [[ $# -ge 2 && -n "$2" ]] || fail "Missing value for $1"
      case "$1" in
        --identity) IDENTITY="$2" ;;
        --team) TEAM="$2" ;;
        --notary-key) NOTARY_KEY="$2" ;;
        --notary-key-id) NOTARY_KEY_ID="$2" ;;
        --notary-issuer) NOTARY_ISSUER="$2" ;;
        --download-prefix) DOWNLOAD_PREFIX="$2" ;;
        --output-dir) OUTPUT="$2" ;;
        --archs) ARCHS="$2" ;;
      esac
      shift 2 ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

for tool in xcodegen xcodebuild codesign xcrun ditto hdiutil plutil shasum python3 security spctl; do
  command -v "$tool" >/dev/null || fail "Required tool not found: $tool"
done
[[ -n "$IDENTITY" && "$IDENTITY" != '-' ]] || fail "Specify a Developer ID Application --identity"
[[ -n "$TEAM" ]] || fail "Specify --team"
[[ -f "$NOTARY_KEY" ]] || fail "Notary key not found at $NOTARY_KEY"
[[ "$OUTPUT" == /* ]] || OUTPUT="$ROOT/$OUTPUT"
if [[ "$ALLOW_DIRTY" -ne 1 && -n "$(git -C "$ROOT" status --porcelain --untracked-files=normal)" ]]; then
  fail "Release requires a clean tree; use --allow-dirty for a local artifact"
fi
mkdir -p "$WORK" "$OUTPUT"
COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
TREE_STATE=clean
[[ -z "$(git -C "$ROOT" status --porcelain --untracked-files=normal)" ]] || TREE_STATE=dirty
ARCHIVE="$WORK/Vamp Control macOS.xcarchive"
DERIVED="${VAMP_CONTROL_RELEASE_DERIVED_DIR:-$WORK/derived}"

log "Building universal Developer ID archive of the website edition"
xcodegen generate --spec "$ROOT/macclient-project.yml" --project "$ROOT"
xcodebuild -quiet -project "$ROOT/MacClient.xcodeproj" -scheme MacClient \
  -configuration Release -sdk macosx -destination 'generic/platform=macOS' \
  -derivedDataPath "$DERIVED" -archivePath "$ARCHIVE" \
  ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM" \
  ENABLE_HARDENED_RUNTIME=YES archive

EXPORT_PLIST="$WORK/ExportOptions.plist"
python3 - "$EXPORT_PLIST" "$TEAM" "$IDENTITY" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as f:
    plistlib.dump({'method': 'developer-id', 'teamID': sys.argv[2],
                   'signingStyle': 'manual', 'signingCertificate': sys.argv[3]}, f)
PY
rm -rf "$WORK/export"
# Xcode signs the nested Sparkle helpers during export, not during a plain build.
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$WORK/export" \
  -exportOptionsPlist "$EXPORT_PLIST"
EXPORTED_APP="$(ls -d "$WORK/export"/*.app | head -n 1)"
[[ -d "$EXPORTED_APP" ]] || fail "Exported app not found in $WORK/export"

INFO="$EXPORTED_APP/Contents/Info.plist"
[[ "$(plutil -extract CFBundleIdentifier raw "$INFO")" == com.mesutcy.remotedesktop.macclient ]] \
  || fail "The exported app is not Vamp Control"
[[ "$(plutil -extract SUFeedURL raw "$INFO")" == https://thevamp.app/control/appcast.xml ]] \
  || fail "Unexpected Vamp Control update feed"

log "Notarizing the app"
ZIP_NOTARY="$WORK/notarization.zip"
ditto -c -k --sequesterRsrc --keepParent "$EXPORTED_APP" "$ZIP_NOTARY"
xcrun notarytool submit "$ZIP_NOTARY" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" \
  --wait --output-format json > "$WORK/notarization-result.json"
python3 - "$WORK/notarization-result.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
if result.get('status') != 'Accepted':
    raise SystemExit(f"App notarization was not accepted: {result}")
PY
xcrun stapler staple "$EXPORTED_APP"

codesign --verify --deep --strict "$EXPORTED_APP"
SIGNING_DETAILS="$(codesign -d --verbose=4 "$EXPORTED_APP" 2>&1)"
[[ "$SIGNING_DETAILS" == *'Authority=Developer ID Application:'* ]] || fail "App must be Developer ID signed"
[[ "$SIGNING_DETAILS" == *'flags='*'(runtime)'* ]] || fail "App must enable Hardened Runtime"
xcrun stapler validate "$EXPORTED_APP"
spctl --assess --type execute --verbose=2 "$EXPORTED_APP"

SPARKLE_BIN="${VAMP_CONTROL_SPARKLE_BIN:-$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin}"
[[ -x "$SPARKLE_BIN/generate_keys" && -x "$SPARKLE_BIN/generate_appcast" && -x "$SPARKLE_BIN/sign_update" ]] \
  || fail "Sparkle tools not found at $SPARKLE_BIN"
PUBLIC_KEY="$("$SPARKLE_BIN/generate_keys" --account "$ACCOUNT" -p)"
[[ "$PUBLIC_KEY" == "$(plutil -extract SUPublicEDKey raw "$INFO")" ]] \
  || fail "Sparkle Keychain public key does not match the exported app"

VERSION="$(plutil -extract CFBundleShortVersionString raw "$INFO")"
BUILD="$(plutil -extract CFBundleVersion raw "$INFO")"
STEM="VampControl-macOS-${VERSION}-build-${BUILD}"
DMG="$OUTPUT/${STEM}-notarized.dmg"
ZIP="$OUTPUT/${STEM}-notarized.zip"
[[ -n "$DOWNLOAD_PREFIX" ]] || DOWNLOAD_PREFIX="https://github.com/Mesutcydev/vamp-suite/releases/download/vamp-control-macos-${VERSION}-build-${BUILD}/"
[[ "$DOWNLOAD_PREFIX" == https://* ]] || fail "Sparkle downloads must use HTTPS"

# Zip of the stapled app: kept for parity with the Sync artifacts.
ditto -c -k --sequesterRsrc --keepParent "$EXPORTED_APP" "$ZIP"

log "Building the disk image"
STAGE="$(mktemp -d "$WORK/dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto "$EXPORTED_APP" "$STAGE/$(basename "$EXPORTED_APP")"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname 'Vamp Control' -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
codesign --force --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER" --wait \
  --output-format json > "$WORK/dmg-notarization-result.json"
python3 - "$WORK/dmg-notarization-result.json" <<'PY'
import json, sys
result = json.load(open(sys.argv[1]))
if result.get('status') != 'Accepted':
    raise SystemExit(f"Disk image notarization was not accepted: {result}")
PY
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

for artifact in "$ZIP" "$DMG"; do
  checksum="$(shasum -a 256 "$artifact" | awk '{print $1}')"
  printf '%s  %s\n' "$checksum" "$(basename "$artifact")" > "$artifact.sha256"
  (cd "$OUTPUT" && shasum -a 256 -c "$(basename "$artifact").sha256")
done

# The appcast is generated from the notarized DMG only. Sparkle fails on
# duplicate archives with the same contents, so the ZIP stays out of the feed folder.
FEED_DIR="$OUTPUT/sparkle"
rm -rf "$FEED_DIR"
mkdir -p "$FEED_DIR"
cp "$DMG" "$FEED_DIR/"
"$SPARKLE_BIN/generate_appcast" --account "$ACCOUNT" --maximum-deltas 0 \
  --download-url-prefix "${DOWNLOAD_PREFIX%/}/" --link https://thevamp.app/control/ \
  -o "$FEED_DIR/appcast.xml" "$FEED_DIR"
# Sign the feed itself, not only the archive, and check it. The feed published today carries a
# signature trailer that does not verify, so nothing could enforce SURequireSignedFeed.
"$SPARKLE_BIN/sign_update" --account "$ACCOUNT" "$FEED_DIR/appcast.xml"
"$SPARKLE_BIN/sign_update" --account "$ACCOUNT" --verify "$FEED_DIR/appcast.xml"
"$SPARKLE_BIN/sign_update" --account "$ACCOUNT" --verify "$DMG" \
  "$(python3 -c "import xml.etree.ElementTree as ET,sys; ns={'s':'http://www.andymatuschak.org/xml-namespaces/sparkle'}; print(ET.parse(sys.argv[1]).find('./channel/item/enclosure').attrib['{'+ns['s']+'}edSignature'])" "$FEED_DIR/appcast.xml")"

log "Notarized app: $ZIP"
log "Notarized disk image: $DMG (commit $COMMIT, tree $TREE_STATE)"
log "Signed Sparkle feed: $FEED_DIR/appcast.xml. Publish the matching release asset and copy the feed to docs/control/appcast.xml."
