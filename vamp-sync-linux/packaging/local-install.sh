#!/bin/sh
# Vamp Sync for Linux — per-user installer for Arch / Omarchy (and other
# Wayland/X11 desktops). Installs under ~/.local by default; no root needed.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
prefix=${PREFIX:-"$HOME/.local"}
bindir="$prefix/bin"
libdir="$prefix/lib/vamp-sync"
appdir="$prefix/share/applications"
icondir="$prefix/share/icons/hicolor/128x128/apps"
state="${XDG_STATE_HOME:-$HOME/.local/state}/vamp-sync-linux"

log() { printf 'Vamp Sync: %s\n' "$*"; }
die() { printf 'Vamp Sync: %s\n' "$*" >&2; exit 1; }

[ -f "$here/vamp-sync-linux" ] || die "Missing vamp-sync-linux next to this installer. Extract the whole archive first."
[ -f "$here/desktop/vamp_sync.py" ] || die "Missing desktop files next to this installer."
[ -x "$here/vamp-sync-linux" ] || chmod +x "$here/vamp-sync-linux" 2>/dev/null || true
[ -x "$here/vamp-sync-linux" ] || die "Could not make vamp-sync-linux executable."

missing=""
for tool in /usr/bin/python3 ffmpeg openssl qrencode ip; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if ! /usr/bin/python3 -c 'import gi; gi.require_version("Gtk", "3.0"); from gi.repository import Gtk' >/dev/null 2>&1; then
  missing="$missing python-gobject/gtk3"
fi
if command -v pacman >/dev/null 2>&1; then
  if [ -n "$missing" ]; then
    die "Missing runtime tools:$missing. On Arch/Omarchy run: sudo pacman -S --needed python-gobject gtk3 ffmpeg openssl qrencode iproute2 librsvg"
  fi
  if ! command -v avahi-publish-service >/dev/null 2>&1; then
    log "Tip: install avahi (and enable avahi-daemon) for automatic LAN discovery."
  fi
  if [ "$(uname -m)" != "x86_64" ]; then
    die "This archive contains an x86_64 host binary. Build from source for $(uname -m)."
  fi
else
  if [ -n "$missing" ]; then
    die "Missing runtime tools:$missing"
  fi
fi
if ! command -v openssl >/dev/null 2>&1 || ! openssl version 2>/dev/null | grep -q '^OpenSSL'; then
  die "OpenSSL 3 or newer is required (Arch: sudo pacman -S openssl)."
fi
if command -v ldd >/dev/null 2>&1; then
  absent=$(ldd "$here/vamp-sync-linux" 2>/dev/null | awk '/not found/ {print $1}' | tr '\n' ' ')
  if [ -n "$absent" ]; then
    die "Missing shared libraries:$absent. On Arch/Omarchy run: sudo pacman -S --needed wayland libxkbcommon libxfixes libx11 libxcb libssl.so=3-64"
  fi
fi

install -d "$bindir" "$libdir/desktop" "$libdir/artwork/SyncBackdrop.imageset" \
  "$libdir/artwork/VampSyncLogo.imageset" "$appdir" "$icondir"
install -m 755 "$here/vamp-sync-linux" "$libdir/vamp-sync-linux"
install -m 644 "$here/desktop/vamp_sync.py" "$libdir/desktop/vamp_sync.py"
install -m 644 "$here/desktop/panel.css" "$libdir/desktop/panel.css"
install -m 644 "$here/artwork/SyncBackdrop.imageset/sync-corridor.png" "$libdir/artwork/SyncBackdrop.imageset/sync-corridor.png"
install -m 644 "$here/artwork/VampSyncLogo.imageset/VampSyncLogo.png" "$libdir/artwork/VampSyncLogo.imageset/VampSyncLogo.png"
install -m 644 "$here/artwork/icon_128.png" "$icondir/vamp-sync.png"
if [ -f "$here/artwork/icon_256.png" ]; then
  install -d "$prefix/share/icons/hicolor/256x256/apps"
  install -m 644 "$here/artwork/icon_256.png" "$prefix/share/icons/hicolor/256x256/apps/vamp-sync.png"
fi
if [ -f "$here/LICENSE" ]; then
  install -m 644 "$here/LICENSE" "$libdir/LICENSE"
fi
if [ -f "$here/NOTICE" ]; then
  install -m 644 "$here/NOTICE" "$libdir/NOTICE"
fi
if [ -f "$here/README.txt" ]; then
  install -m 644 "$here/README.txt" "$libdir/README.txt"
fi

launcher="$bindir/vamp-sync"
cat > "$launcher" <<LAUNCHER
#!/bin/sh
export VAMP_SYNC_HOST='$libdir/vamp-sync-linux'
export VAMP_SYNC_ARTWORK='$libdir/artwork'
exec /usr/bin/python3 '$libdir/desktop/vamp_sync.py' "\$@"
LAUNCHER
chmod 755 "$launcher"

esc_launcher=$(printf '%s' "$launcher" | sed 's/[&|]/\\&/g')
sed "s|^Exec=vamp-sync$|Exec=$esc_launcher|" "$here/vamp-sync.desktop" > "$appdir/app.thevamp.SyncLinux.desktop"
chmod 644 "$appdir/app.thevamp.SyncLinux.desktop"
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q "$appdir" >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -f -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
fi

log "Installed $launcher"
log "Open Vamp Sync from the app menu, or run: $launcher"
if [ "${VAMP_LAUNCH:-0}" = "1" ]; then
  mkdir -p "$state"
  nohup "$launcher" >>"$state/launch.log" 2>&1 &
  log "Vamp Sync panel is opening. Log: $state/launch.log"
fi
