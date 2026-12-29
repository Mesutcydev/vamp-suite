#!/bin/sh
# Builds static Linux release archives of Vamp Control.
#
#   ./packaging/build-release.sh [output-dir]
#
# Produces vamp-control-linux-<version>-linux-<arch>.tar.gz for arm64 and amd64,
# each containing the binary, the user installer, desktop entry, icon, and README.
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
cd "$root"

for arch in arm64 amd64; do
  echo "Building linux/${arch}"
  CGO_ENABLED=0 GOOS=linux GOARCH="$arch" GOARM64="v8.0" \
    go build -trimpath -ldflags "-s -w" -o "vamp-control-linux-$arch" .

  name="vamp-control-linux-$version-linux-$arch"
  dir="$out/$name"
  rm -rf "$dir"
  mkdir -p "$dir/packaging"
  install -m 755 "vamp-control-linux-$arch" "$dir/vamp-control-linux"
  install -m 755 "$here/install.sh" "$dir/packaging/install.sh"
  install -m 644 "$here/vamp-control.desktop" "$dir/packaging/vamp-control.desktop"
  install -m 644 "$here/vamp-control.svg" "$dir/packaging/vamp-control.svg"
  install -m 644 "$root/README.md" "$dir/README.md"
  rm -f "vamp-control-linux-$arch"

  tarball="$out/$name.tar.gz"
  rm -f "$tarball"
  tar --no-xattrs -czf "$tarball" -C "$out" "$name"
  rm -rf "$dir"
done

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$out" && sha256sum vamp-control-linux-*.tar.gz > SHA256SUMS)
else
  (cd "$out" && shasum -a 256 vamp-control-linux-*.tar.gz > SHA256SUMS)
fi
ls -l "$out"
