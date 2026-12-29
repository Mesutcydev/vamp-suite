#!/bin/sh
# Builds a one-click handoff zip for Omarchy / Arch desktops.
#
#   ./packaging/build-handoff-zip.sh
#
# The archive contains both Linux binaries, a clickable "Install Vamp Control.desktop"
# launcher, install-and-run.sh, the app icon, the desktop entry template, and README.txt.
# Drop it on an Omarchy machine, extract, and double-click the launcher (or run
# ./install-and-run.sh in a terminal).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
out=${1:-"$root/dist"}
version=$(sed -n 's/^const appVersion = "\(.*\)"$/\1/p' "$root/engine.go")
if [ -z "$version" ]; then
  echo "Could not read appVersion from engine.go" >&2
  exit 1
fi

mkdir -p "$out"
stage="$out/.handoff-stage"
rm -rf "$stage"
folder="vamp-control-linux-$version"
dir="$stage/$folder"
mkdir -p "$dir"

cd "$root"
for arch in amd64 arm64; do
  echo "Building linux/${arch}"
  CGO_ENABLED=0 GOOS=linux GOARCH="$arch" GOARM64="v8.0" \
    go build -trimpath -ldflags "-s -w" -o "$dir/vamp-control-linux-$arch" .
  chmod 755 "$dir/vamp-control-linux-$arch"
done

install -m 755 "$here/handoff/install-and-run.sh" "$dir/install-and-run.sh"
install -m 644 "$here/vamp-control.desktop" "$dir/vamp-control.desktop"
install -m 644 "$here/vamp-control.svg" "$dir/vamp-control.svg"
install -m 644 "$here/handoff/README.txt" "$dir/README.txt"
install -m 755 "$here/handoff/Install Vamp Control.desktop" "$dir/Install Vamp Control.desktop"

zip="$out/vamp-control-linux-$version-handoff.zip"
rm -f "$zip"
(cd "$stage" && zip -q -r -X "$zip" "$folder")
rm -rf "$stage"

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$out" && sha256sum "$(basename "$zip")" > "$(basename "$zip").sha256")
else
  (cd "$out" && shasum -a 256 "$(basename "$zip")" > "$(basename "$zip").sha256")
fi
cat "$out/$(basename "$zip").sha256"
ls -l "$zip"
