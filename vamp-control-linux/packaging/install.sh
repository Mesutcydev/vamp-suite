#!/bin/sh
# Vamp Control for Linux — per-user installer.
#
#   ./packaging/install.sh              install to ~/.local (or $PREFIX)
#   ./packaging/install.sh --uninstall  remove the installed files
#
# Builds the Go binary first when it is missing and Go is available.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
prefix=${PREFIX:-"$HOME/.local"}
bindir="$prefix/bin"
appdir="$prefix/share/applications"
icondir="$prefix/share/icons/hicolor/scalable/apps"
bin="$bindir/vamp-control"
desktop="$appdir/vamp-control.desktop"
icon="$icondir/vamp-control.svg"

uninstall() {
  rm -f "$bin" "$desktop" "$icon"
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q "$appdir" >/dev/null 2>&1 || true
  fi
  if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -f -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
  fi
  echo "Removed Vamp Control from $prefix"
  echo "Your identity and trusted Macs are kept in ${XDG_CONFIG_HOME:-$HOME/.config}/vamp-control-linux"
  exit 0
}

case "${1:-}" in
  --uninstall) uninstall ;;
  --help|-h)
    echo "Usage: $0 [--uninstall]"
    echo "Installs vamp-control to $bindir and adds a desktop entry."
    exit 0
    ;;
esac

# Build the current-platform binary when the checkout has none yet.
if [ ! -x "$root/vamp-control-linux" ]; then
  if command -v go >/dev/null 2>&1; then
    echo "Building vamp-control-linux…"
    (cd "$root" && CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o vamp-control-linux .)
  else
    echo "Vamp Control is not built yet. Install Go 1.24+ (sudo pacman -S --needed go) and run:" >&2
    echo "  cd $root && go build -o vamp-control-linux ." >&2
    exit 1
  fi
fi

install -d "$bindir" "$appdir" "$icondir"
install -m 755 "$root/vamp-control-linux" "$bin"
# 0.1.0-rc3 kept its program and a stand-in ffmpeg under these names.
rm -f "$bindir/vamp-control.bin" "$prefix/lib/vamp-control/ffmpeg"
rmdir "$prefix/lib/vamp-control" 2>/dev/null || true
install -m 644 "$here/vamp-control.svg" "$icon"
# Point the menu entry at the exact installed path so it works without ~/.local/bin on PATH.
sed "s|^Exec=vamp-control\$|Exec=$bin|" "$here/vamp-control.desktop" > "$desktop"
chmod 644 "$desktop"

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q "$appdir" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -f -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
fi

missing=""
for tool in openssl ffmpeg; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    missing="$missing $tool"
  elif [ "$tool" = openssl ] && ! openssl version 2>/dev/null | grep -q '^OpenSSL'; then
    echo "Warning: $(openssl version 2>/dev/null) is not OpenSSL 3; TLS-PSK needs OpenSSL." >&2
  fi
done
if [ -n "$missing" ]; then
  echo "Missing runtime tools:$missing" >&2
  if command -v pacman >/dev/null 2>&1; then
    echo "Install them with: sudo pacman -S --needed$missing" >&2
  fi
fi
if ! command -v chromium >/dev/null 2>&1 && ! command -v chromium-browser >/dev/null 2>&1 &&
   ! command -v google-chrome >/dev/null 2>&1 && ! command -v brave >/dev/null 2>&1; then
  echo "Note: no Chromium-family browser found; Vamp Control falls back to your default browser." >&2
fi

echo "Installed: $bin"
echo "Menu entry: $desktop"
echo "Launch Vamp Control from your app menu, or run: $bin"
