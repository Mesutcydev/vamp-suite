#!/usr/bin/env bash
#
# Build and upload the Mac App Store (sandboxed, Sparkle-free) Vamp Control build to ASC.
# Prefer scripts/archive-vamp-app-store.sh for reproducible archives.
#
# Usage:
#   VAMP_TEAM_ID=<TEAM> VAMP_NOTARY_KEY=<.p8> VAMP_NOTARY_KEY_ID=<ID> VAMP_NOTARY_ISSUER=<UUID> \
#     scripts/release-macclient-appstore.sh [--version 2.0.0 --build 75]
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPEC="$ROOT/macclient-appstore-project.yml"
CORE_SPEC="$ROOT/macclient-core-project.yml"
PROJECT="$ROOT/MacClient-AppStore.xcodeproj"
SCHEME="MacClientAppStore"
WORK_DIR="$ROOT/.packaging-macclient-appstore"
ARCHIVE_PATH="$WORK_DIR/Vamp Control AppStore.xcarchive"
EXPORT_DIR="$WORK_DIR/export"
EXPORT_PLIST="$WORK_DIR/export-options.plist"
DIST_DIR="$ROOT/dist"

TEAM_ID="${VAMP_TEAM_ID:-${VAMP_CONTROL_TEAM_ID:-}}"
NOTARY_KEY="${VAMP_NOTARY_KEY:-}"
NOTARY_KEY_ID="${VAMP_NOTARY_KEY_ID:-}"
NOTARY_ISSUER="${VAMP_NOTARY_ISSUER:-}"
fail() { echo "release-macclient-appstore: $*" >&2; exit 1; }
[[ -n "$TEAM_ID" ]] || fail "Set VAMP_TEAM_ID (or VAMP_CONTROL_TEAM_ID)"
[[ -n "$NOTARY_KEY" && -n "$NOTARY_KEY_ID" && -n "$NOTARY_ISSUER" ]] \
  || fail "Set VAMP_NOTARY_KEY, VAMP_NOTARY_KEY_ID, and VAMP_NOTARY_ISSUER"
AUTH_ARGS=(
  -authenticationKeyPath "$NOTARY_KEY"
  -authenticationKeyID "$NOTARY_KEY_ID"
  -authenticationKeyIssuerID "$NOTARY_ISSUER"
)

command -v xcodegen >/dev/null 2>&1 || fail "xcodegen not found (brew install xcodegen)"
[[ -f "$SPEC" && -f "$CORE_SPEC" ]] || fail "macclient-appstore-project.yml or macclient-core-project.yml not found"
[[ -f "$NOTARY_KEY" ]] || fail "App Store Connect API key not found at $NOTARY_KEY"

CUR_VER="$(grep -m1 -oE 'MARKETING_VERSION: [0-9.]+' "$CORE_SPEC" | sed 's/MARKETING_VERSION: //')"
CUR_BUILD="$(grep -m1 -oE 'CURRENT_PROJECT_VERSION: [0-9]+' "$CORE_SPEC" | sed 's/CURRENT_PROJECT_VERSION: //')"
[[ -n "$CUR_VER" && -n "$CUR_BUILD" ]] || fail "could not read version/build from $CORE_SPEC"

VERSION="$CUR_VER"
BUILD=$((CUR_BUILD + 1))
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) VERSION="$2"; shift 2;;
    --build) BUILD="$2"; shift 2;;
    *) fail "unknown arg: $1";;
  esac
done

echo "==> Uploading Vamp Control (Mac App Store) ${VERSION} (build ${BUILD})  [was ${CUR_VER}/${CUR_BUILD}]"

CORE_SPEC_BACKUP="$(mktemp "${TMPDIR:-/tmp}/macclient-core-project.XXXXXX.yml")"
cp "$CORE_SPEC" "$CORE_SPEC_BACKUP"
RELEASE_SUCCEEDED=0
cleanup_core_spec() {
  if [[ "$RELEASE_SUCCEEDED" -ne 1 && -f "$CORE_SPEC_BACKUP" ]]; then
    cp "$CORE_SPEC_BACKUP" "$CORE_SPEC"
    if command -v xcodegen >/dev/null 2>&1 && [[ -f "$SPEC" ]]; then
      xcodegen generate --spec "$SPEC" >/dev/null || true
    fi
  fi
  rm -f "$CORE_SPEC_BACKUP"
}
trap cleanup_core_spec EXIT

sed -i '' \
  "s/MARKETING_VERSION: ${CUR_VER}/MARKETING_VERSION: ${VERSION}/; s/CURRENT_PROJECT_VERSION: ${CUR_BUILD}/CURRENT_PROJECT_VERSION: ${BUILD}/" \
  "$CORE_SPEC"
xcodegen generate --spec "$SPEC" >/dev/null

chmod -R u+w "$WORK_DIR" 2>/dev/null || true
rm -rf "$WORK_DIR"
mkdir -p "$DIST_DIR" "$WORK_DIR"

echo "==> Archiving MacClientAppStore (Release)"
xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -archivePath "$ARCHIVE_PATH" \
  -allowProvisioningUpdates \
  "${AUTH_ARGS[@]}" \
  archive

echo "==> Verifying App Store bundle contents"
python3 "$ROOT/scripts/verify-vamp-store-bundle.py" control \
  "$ARCHIVE_PATH/Products/Applications/Vamp Control.app"

cat >"$EXPORT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>destination</key>
  <string>upload</string>
  <key>method</key>
  <string>app-store-connect</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>teamID</key>
  <string>${TEAM_ID}</string>
</dict>
</plist>
EOF

echo "==> Exporting and uploading to App Store Connect"
xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -allowProvisioningUpdates \
  "${AUTH_ARGS[@]}"

signed_pkg=""
if [[ -d "$EXPORT_DIR" ]]; then
  signed_pkg="$(find "$EXPORT_DIR" -maxdepth 1 -name '*.pkg' 2>/dev/null | head -n 1 || true)"
fi
if [[ -n "$signed_pkg" ]]; then
  dest_pkg="$DIST_DIR/Vamp-Control-${VERSION}-build-${BUILD}-appstore.pkg"
  cp "$signed_pkg" "$dest_pkg"
  echo "==> Saved local copy: $dest_pkg"
else
  echo "==> Uploaded directly to App Store Connect (no local .pkg produced for destination=upload)"
fi

echo "==> Patching App Store Connect metadata"
python3 "$ROOT/scripts/update-asc-metadata.py" macclient

RELEASE_SUCCEEDED=1

if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  push() { git push origin main 2>/dev/null || { git pull --rebase origin main && git push origin main; }; }
  (
    cd "$ROOT"
    stage_files=(macclient-core-project.yml macclient-appstore-project.yml)
    for candidate in scripts/release-macclient-appstore.sh scripts/update-asc-metadata.py; do
      if git ls-files --error-unmatch "$candidate" >/dev/null 2>&1; then
        stage_files+=("$candidate")
      fi
    done
    git add -- "${stage_files[@]}"
    git commit -m "MacClient App Store ${VERSION} (build ${BUILD}): uploaded to ASC"
    push
  ) || echo "WARN: source commit/push skipped (nothing to commit or push failed)"
fi

echo ""
echo "✅ Vamp Control ${VERSION} (build ${BUILD}) uploaded to App Store Connect."
echo "   Finish review in App Store Connect when processing completes."
