# Vamp Sync for Linux

Native Linux host for Vamp Control and Vamp Stream. Control clients that request desktop mode receive the desktop; Stream opens the app browser and begins capture when a window is selected.

The host supports three display backends:

- **X11** (Xorg sessions on any EWMH window manager): XComposite for window capture, XTEST for input, and one combined root surface for the desktop.
- **Hyprland Wayland** (Omarchy and other Hyprland sessions): the `ext-image-copy-capture` protocol for desktop and window capture, `ext-foreign-toplevel-list` for window identity, `wlr-virtual-pointer` and `zwp-virtual-keyboard` for input, Hyprland IPC for window management, multi-monitor selection/secondary streams, and `wl-clipboard` for optional clipboard sharing. 
- **Other Wayland desktops** (GNOME, KDE Plasma): the XDG Desktop Portal ScreenCast flow. View only: no remote input, app windows or display selection. Log in with Xorg for those.

All backends use FFmpeg for H.264 (VAAPI or NVENC when they work, libx264 otherwise), Avahi for discovery, signed signaling, pairing and the existing encrypted Vamp data protocol.

## Install the desktop app

Choose the package for your distribution:

- **Omarchy / Arch:** extract the local installer ZIP and run `./install.sh`. It installs under `~/.local` without requiring root, adds a **Vamp Sync** app-menu entry, and checks that the runtime tools are present.
- **Debian / Ubuntu:** extract the Debian installer ZIP and run `./install.sh` on Debian 12, Ubuntu 24.04, or a newer compatible release. The archive includes amd64 and arm64 packages.

Open **Vamp Sync** from the app menu or run `vamp-sync`. The host runs as your regular desktop user.

The installer does not enable discovery or remote control by default. Click **Start host** in the panel, then choose a private network in the pairing card. Use **Remote control** to allow paired devices to use the pointer, keyboard, and window controls; leave it off for View Only.

## Build and open the panel

Install Go 1.24 or newer.

On Debian or Ubuntu:

```sh
sudo apt-get install build-essential pkg-config libssl-dev libx11-dev libx11-xcb-dev \
  libxcb-composite0-dev libxcb-xtest0-dev libxcb-screensaver0-dev libxcb-shm0-dev \
  libwayland-dev libxkbcommon-dev libxfixes-dev \
  ffmpeg avahi-daemon avahi-utils \
  python3-gi gir1.2-gtk-3.0 qrencode iproute2 librsvg2-common
cd vamp-sync-linux
go build -o build/vamp-sync-linux .
./vamp-sync
```

On Arch / Omarchy:

```sh
sudo pacman -S --needed base-devel pkgconf openssl libx11 libxcb libxfixes wayland libxkbcommon \
  ffmpeg avahi python-gobject gtk3 qrencode iproute2 librsvg
cd vamp-sync-linux
go build -o build/vamp-sync-linux .
./vamp-sync
```

The Wayland protocol headers/sources are generated and checked in under `wayland/` and
the `wayland_proto_*.c` files. `wayland/protocols/regen.sh` regenerates them with
`wayland-scanner` if needed; end users do not need `wayland-protocols` installed.

The GTK panel follows Vamp Sync on macOS, including its branded backdrop, pairing QR
code, host fingerprint, stream status, access controls, trusted devices, and settings
menu. Click **Start host**, then choose a private network in the pairing card. Use the
**Remote control** switch to grant remote input. The panel can hide in the tray on
desktops that support it. Other desktops keep it available in the taskbar. The settings
menu offers **Export diagnostics…**.

For terminal-only operation, run the following from an active local X11 or Hyprland
Wayland login as your desktop user. Replace the address with one assigned to the Linux
machine on your private LAN.

```sh
./build/vamp-sync-linux --bind 192.168.1.20 --discover --control
```

`--control` enables remote mouse and keyboard, app activation, resizing, and polite
close requests for paired devices. Omit it for View Only. The host requires
systemd-logind and an active, unlocked local desktop session. On X11 it also requires
the X11 Screen Saver extension and an EWMH window manager. On Wayland it requires
Hyprland (for IPC window management and the virtual input/capture protocols). The
default bind address is IPv4 loopback. Updated clients are sealed-token only; to
accept an older client that sends a plaintext session token, add the explicit
`--allow-legacy-clients` flag (not recommended). For a Tailscale connection, bind the IPv4
address assigned to `tailscale0`, omit `--discover`, and add that address manually in
Vamp. Use a LAN or private tailnet. Do not forward ports at the router.

To enable app launch, install `gtk-launch` (from `libgtk-3-bin` on Debian/Ubuntu,
`gtk3` on Arch) and add one `--app 'desktop-id,APP-ID,Display Name'` flag for each
application you want to allow. Use its installed desktop entry ID and the class/app
ID reported by `xprop WM_CLASS` on X11 or `hyprctl clients` on Wayland. To opt in to
plaintext clipboard sharing, install `xclip` on X11 or `wl-clipboard` on Wayland and
add `--clipboard`. Both features require `--control`.

1. In Vamp Control or Stream, pick the host or enter its address on port `9471`.
2. Compare the host fingerprint displayed in the client with the Linux terminal before accepting it.
3. Compare the phone or tablet fingerprint displayed in Vamp with the pending fingerprint in the Linux panel or terminal. Type `approve <full-fingerprint>` (or enter it in the panel) only after they match. Type `deny` to decline.
4. In Stream, select a running app window. In Control, select the desktop or a window if the client offers that picker.

Signaling uses `9471`, with TLS-PSK on `9473` for clients that discover it. The session data connection on `9472` requires the ECIES-sealed per-session key. The host supports one active device at a time.

Local commands are `status`, `approve <fingerprint>`, `deny`, `disconnect`, `revoke <fingerprint>`, `diagnose`, and `quit`. The identity and approved fingerprints live in the private state directory under `${XDG_CONFIG_HOME:-$HOME/.config}/vamp-sync-linux`. The terminal command runs in the foreground and stops when its terminal closes. The panel manages its host until you choose **Stop host** or **Quit Vamp Sync**.

## Compatibility and scope

| Capability | Linux behavior |
| --- | --- |
| Desktop and app streaming | H.264 SDR at up to 60 fps, or 120 fps with **120 fps** turned on (`--fps 120`), which needs a VAAPI or NVENC encoder. View-only portal desktops stay at 24 fps. On X11, desktop uses one combined root surface and an app window uses its backing pixmap. On Hyprland Wayland, desktop uses the selected output, app windows use an image-copy capture session for that toplevel, multiple monitors are listed and selectable, and up to four displays can stream simultaneously. Wayland static-screen damage is skipped to keep the encoder idle; rotated outputs capture in upright logical orientation. |
| Discovery and pairing | Avahi on LAN, manual LAN or Tailscale address, mutual identity verification, persistent pairing, revoke and reconnect. Sealed session tokens are required by default; `--allow-legacy-clients` is an explicit opt-in for older clients sending plaintext tokens. |
| Remote input | Pointer movement, buttons, dragging, scrolling, physical keys and text representable by the active keyboard layout. Wayland uses a virtual pointer/keyboard with a full macOS-to-evdev key map; X11 uses XTEST with an expanded key map and draws a software cursor for clients that do not negotiate cursorless capture. Shared bounds/control-character validation runs before both backends. Window-target input requires the window to be focused and maps against live window bounds; relative motion is confined. |
| Window management | Lists open windows, launches configured apps, activates windows, requests adaptive or original sizing, and requests normal close. The window manager can constrain requests. |
| Desktop permission | Active-session and lock-state checks gate capture and input. Locking or losing the desktop session ends the stream. |
| Clipboard | Optional plaintext copy and paste over the authenticated channel (`xclip` on X11, `wl-clipboard` on Wayland with MIME-type fallback). The panel has a Clipboard sharing switch. |
| Tray | Uses StatusNotifierItem via Ayatana AppIndicator when available (including Wayland), falling back to `Gtk.StatusIcon` on X11 trays. |
| Unsupported surfaces | Remote input and app windows on Wayland compositors other than Hyprland, per-monitor selection on X11 (reported as one combined desktop), Remote Unlock, file transfers, audio, HDR, HEVC, Terminal Mode, adaptive server-side bitrate control, app-allowlist management in the panel (use `--app` on the command line), and monitor hot-plug detection mid-session. |

Protocol and headless Linux tests exercise the wire and X11/Wayland pipeline. The
[tester specification](TESTING.md) defines the physical-device release checks for
Control and Stream.

## Reports

After reproducing a problem, type `diagnose` in the Linux console, or choose **Export diagnostics…** in the panel. Attach the named `vamp-sync-linux-diagnostics-*.json` file and the reproduction details in [TESTING.md](TESTING.md). The local ring buffer uses fixed event codes with counts and timing. It excludes source IPs, names, fingerprints, pairing secrets, terminal or input text, and captured content.
