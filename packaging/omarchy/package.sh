#!/bin/sh
# Builds one zip with Vamp Sync and Vamp Control for Omarchy / Arch (x86-64).
# Needs Linux x86-64 with Go, the vamp-sync-linux build libraries, zip and unzip.
# Usage: packaging/omarchy/package.sh [output-directory]
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repository=$(CDPATH= cd -- "$here/../.." && pwd)
out=${1:-"$repository/dist"}
mkdir -p -- "$out"
out=$(CDPATH= cd -- "$out" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

sh "$repository/vamp-sync-linux/packaging/package-omarchy.sh" "$work/sync"
sh "$repository/vamp-control-linux/packaging/build-handoff-zip.sh" "$work/control"
unzip -q "$work"/control/*.zip -d "$work/control"

stage="$work/Vamp-Omarchy"
mkdir "$stage"
mv "$work"/sync/vamp-sync-linux-*-omarchy "$stage/vamp-sync"
mkdir "$stage/vamp-control"
for file in vamp-control-linux-amd64 install-and-run.sh vamp-control.desktop vamp-control.svg; do
  mv "$work"/control/vamp-control-linux-*/"$file" "$stage/vamp-control/"
done
install -m 755 "$here/install.sh" "$stage/install.sh"
install -m 755 "$here/Install Vamp.desktop" "$stage/Install Vamp.desktop"
install -m 644 "$here/README.txt" "$stage/README.txt"
install -m 644 "$repository/LICENSE" "$repository/NOTICE" "$stage/"

sync=$("$stage/vamp-sync/vamp-sync-linux" --version)
control=$("$stage/vamp-control/vamp-control-linux-amd64" --version | awk '{print $2}')
archive="$out/Vamp-Omarchy-Sync-$sync-Control-$control.zip"
rm -f -- "$archive"
(cd "$work" && zip -r -q -X "$archive" Vamp-Omarchy)
printf '%s\n' "$archive"
