#!/bin/sh
# Vamp Control for Linux — one-step setup and launch for Omarchy / Arch.
# Run by double-clicking "Install Vamp Control.desktop", or in a terminal:
#   ./install-and-run.sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)

log() { printf 'Vamp Control: %s\n' "$*"; }
notify() {
  if command -v notify-send >/dev/null 2>&1; then
    notify-send -a "Vamp Control" "Vamp Control" "$*" >/dev/null 2>&1 || true
  fi
}
die() {
  printf 'Vamp Control: %s\n' "$*" >&2
  notify "$*"
  exit 1
}

case "$(uname -s):$(uname -m)" in
  Linux:x86_64 | Linux:amd64) bin="$here/vamp-control-linux-amd64" ;;
  Linux:aarch64 | Linux:arm64) bin="$here/vamp-control-linux-arm64" ;;
  *) die "This package runs on Linux x86_64 or arm64. Found $(uname -s) $(uname -m)." ;;
esac
[ -f "$bin" ] || die "Missing $(basename "$bin") next to this script. Extract the whole zip and try again."
# Some GUI archive tools drop the executable bit on extraction.
[ -x "$bin" ] || chmod +x "$bin" 2>/dev/null || true
[ -x "$bin" ] || die "Could not make $(basename "$bin") executable. Right-click it, open Properties, enable Execute, or run: chmod +x '$bin'"

# Runtime tools: OpenSSL 3 for TLS-PSK signaling and ffmpeg for H.264 decoding.
missing=""
command -v openssl >/dev/null 2>&1 || missing="$missing openssl"
command -v ffmpeg >/dev/null 2>&1 || missing="$missing ffmpeg"
if [ -n "$missing" ]; then
  log "Installing missing packages:$missing"
  if command -v pacman >/dev/null 2>&1; then
    if [ "$(id -u)" = "0" ]; then
      # shellcheck disable=SC2086
      pacman -S --noconfirm --needed $missing
    elif [ -t 0 ] && command -v sudo >/dev/null 2>&1; then
      # shellcheck disable=SC2086
      sudo pacman -S --noconfirm --needed $missing || die "Could not install$missing. Run: sudo pacman -S --needed$missing"
    elif command -v pkexec >/dev/null 2>&1; then
      # shellcheck disable=SC2086
      pkexec pacman -S --noconfirm --needed $missing || die "Could not install$missing. Run: sudo pacman -S --needed$missing"
    else
      die "Install these packages first:$missing"
    fi
  else
    die "Install these tools first:$missing"
  fi
fi
if command -v openssl >/dev/null 2>&1 && ! openssl version 2>/dev/null | grep -q '^OpenSSL'; then
  die "Found $(openssl version 2>/dev/null), which lacks TLS-PSK. Install OpenSSL 3 (Arch: sudo pacman -S openssl) and run this again."
fi

prefix=${PREFIX:-"$HOME/.local"}
bindir="$prefix/bin"
appdir="$prefix/share/applications"
icondir="$prefix/share/icons/hicolor/scalable/apps"
install -d "$bindir" "$appdir" "$icondir"
install -m 755 "$bin" "$bindir/vamp-control"
# 0.1.0-rc3 kept its program and a stand-in ffmpeg under these names.
rm -f "$bindir/vamp-control.bin" "$prefix/lib/vamp-control/ffmpeg"
rmdir "$prefix/lib/vamp-control" 2>/dev/null || true
install -m 644 "$here/vamp-control.svg" "$icondir/vamp-control.svg"
sed "s|^Exec=vamp-control\$|Exec=$bindir/vamp-control|" "$here/vamp-control.desktop" > "$appdir/vamp-control.desktop"
chmod 644 "$appdir/vamp-control.desktop"
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q "$appdir" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -f -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
fi

if [ "${VAMP_HANDOFF_NO_LAUNCH:-0}" = "1" ]; then
  log "Installed $bindir/vamp-control (launch skipped)."
  exit 0
fi

state="${XDG_STATE_HOME:-$HOME/.local/state}/vamp-control-linux"
mkdir -p "$state"
log "Starting Vamp Control from $bindir/vamp-control"
nohup "$bindir/vamp-control" >"$state/launch.log" 2>&1 &
notify "Vamp Control is opening."
log "Vamp Control is opening. If no window appears, check $state/launch.log"
