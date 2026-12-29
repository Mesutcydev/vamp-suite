#!/bin/sh
# Installs Vamp Sync (share this PC) and Vamp Control (control another computer)
# for the current user on Omarchy or Arch Linux.
#
#   ./install.sh               install or update both
#   ./install.sh --uninstall   remove both; pairings are kept
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
local=${PREFIX:-"$HOME/.local"}
say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nVamp: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" != 0 ] || die "Run this as your normal user, without sudo. It asks for your password when it needs it."

if pgrep -u "$(id -u)" -f "$local/(bin/vamp-control|lib/vamp-(sync|control)/)" >/dev/null 2>&1; then
  die "Close Vamp Sync and Vamp Control first, then run this again."
fi

if [ "${1:-}" = --uninstall ]; then
  rm -rf "$local/lib/vamp-sync"
  rm -f "$local/bin/vamp-sync" "$local/bin/vamp-control" \
    "$local/share/applications/app.thevamp.SyncLinux.desktop" \
    "$local/share/applications/vamp-control.desktop" \
    "$local/share/icons/hicolor/128x128/apps/vamp-sync.png" \
    "$local/share/icons/hicolor/256x256/apps/vamp-sync.png" \
    "$local/share/icons/hicolor/scalable/apps/vamp-control.svg"
  say "Removed. Pairings stay in ~/.config/vamp-sync-linux and ~/.config/vamp-control-linux."
  exit 0
fi

[ "$(uname -s):$(uname -m)" = Linux:x86_64 ] || die "This package is for 64-bit Intel and AMD PCs. Found $(uname -s) $(uname -m)."
command -v pacman >/dev/null 2>&1 || die "This package is for Omarchy and Arch Linux."

# Newer Arch has OpenSSL 4 and keeps version 3, which Vamp Sync uses, in a package of its own.
packages="python-gobject gtk3 ffmpeg openssl libssl.so=3-64 qrencode iproute2 librsvg wayland libxkbcommon libx11 libxcb libxfixes avahi wl-clipboard"
browser=
for b in chromium google-chrome-stable google-chrome brave-browser brave microsoft-edge-stable vivaldi-stable; do
  if command -v "$b" >/dev/null 2>&1; then browser=$b; break; fi
done
[ -n "$browser" ] || packages="$packages chromium"
# shellcheck disable=SC2086
missing=$(pacman -T $packages || true)
if [ -n "$missing" ]; then
  say "Installing needed packages:" $missing
  # shellcheck disable=SC2086
  sudo pacman -S --needed $missing || die "Those packages could not be installed. Update Omarchy first (Menu > Update), then run this again."
fi

say "Installing Vamp Control"
VAMP_HANDOFF_NO_LAUNCH=1 sh "$here/vamp-control/install-and-run.sh"
say "Installing Vamp Sync"
sh "$here/vamp-sync/install.sh"

# Omarchy blocks all incoming connections, which hides Vamp Sync from other devices.
if grep -qs '^ENABLED=yes' /etc/ufw/ufw.conf; then
  dev=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  net=$([ -z "$dev" ] || ip -4 route show dev "$dev" scope link | awk '$1 ~ /^(10|172|192)\..*\// {print $1; exit}')
  if [ -n "$net" ]; then
    say "This PC's firewall blocks incoming connections, so other devices cannot reach Vamp Sync."
    rule="ufw allow from $net to any port 9471:9473 proto tcp"
    answer=
    if [ -t 0 ]; then
      printf 'Allow devices on this network (%s) to reach Vamp Sync? [y/N] ' "$net"
      read -r answer || true
    fi
    case "$answer" in
      [yY]*) sudo $rule comment 'Vamp Sync' || printf 'That did not work. To try again: sudo %s\n' "$rule" ;;
      *) printf 'Not changed. To allow it later: sudo %s\n' "$rule" ;;
    esac
  fi
fi
if command -v systemctl >/dev/null 2>&1 && ! systemctl is-active --quiet avahi-daemon; then
  printf '\nTo let other devices find this PC by name: sudo systemctl enable --now avahi-daemon\n'
fi

say "Done. Open Vamp Sync or Vamp Control from the app menu (Super + Space)."
