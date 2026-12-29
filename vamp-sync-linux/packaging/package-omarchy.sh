#!/bin/sh
# Build a self-contained per-user Vamp Sync for Linux archive for Omarchy/Arch.
# Usage: packaging/package-omarchy.sh [output-directory]
set -eu

source_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
repository=$(dirname -- "$source_dir")
output_dir=${1:-"$source_dir/build/release"}
mkdir -p -- "$output_dir"
output_dir=$(CDPATH= cd -- "$output_dir" && pwd)
version=$(awk -F '"' '/^const version = "/ { print $2; exit }' "$source_dir/diagnostics.go")
release="vamp-sync-linux-${version}-omarchy"
stage="$output_dir/$release"
rm -rf -- "$stage"
mkdir -p "$stage/desktop" "$stage/artwork/SyncBackdrop.imageset" "$stage/artwork/VampSyncLogo.imageset"

cd -- "$source_dir"
go build -trimpath -buildvcs=false -ldflags='-s -w' -o "$stage/vamp-sync-linux" .
chmod 755 "$stage/vamp-sync-linux"
# A cross-compiled binary cannot run here.
[ "$(go env GOARCH)" != "$(go env GOHOSTARCH)" ] || test "$("$stage/vamp-sync-linux" --version)" = "$version" || {
  printf '%s\n' "Built binary version does not match source version $version." >&2
  exit 1
}
install -m 644 desktop/vamp_sync.py "$stage/desktop/vamp_sync.py"
install -m 644 desktop/panel.css "$stage/desktop/panel.css"
assets="$repository/Sources/HostApp/Assets.xcassets"
install -m 644 "$assets/SyncBackdrop.imageset/sync-corridor.png" "$stage/artwork/SyncBackdrop.imageset/sync-corridor.png"
install -m 644 "$assets/VampSyncLogo.imageset/VampSyncLogo.png" "$stage/artwork/VampSyncLogo.imageset/VampSyncLogo.png"
install -m 644 "$assets/VampSyncIcon.appiconset/icon_128.png" "$stage/artwork/icon_128.png"
install -m 644 "$assets/VampSyncIcon.appiconset/icon_256.png" "$stage/artwork/icon_256.png"
install -m 644 packaging/local-install.sh "$stage/install.sh"
chmod 755 "$stage/install.sh"
install -m 644 packaging/README-omarchy.txt "$stage/README.txt"
install -m 644 desktop/vamp-sync.desktop "$stage/vamp-sync.desktop"
install -m 644 "$repository/LICENSE" "$stage/LICENSE"
install -m 644 "$repository/NOTICE" "$stage/NOTICE"
cd -- "$stage"
sha256sum install.sh README.txt vamp-sync.desktop vamp-sync-linux desktop/vamp_sync.py desktop/panel.css \
  artwork/icon_128.png artwork/icon_256.png artwork/SyncBackdrop.imageset/sync-corridor.png \
  artwork/VampSyncLogo.imageset/VampSyncLogo.png LICENSE NOTICE > SHA256SUMS

cd -- "$output_dir"
archive="$output_dir/Vamp-Sync-Linux-${version}-Omarchy.zip"
rm -f -- "$archive"
zip -r -q "$archive" "$release"
printf '%s\n' "$archive"
