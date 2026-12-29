Vamp Sync 0.3.3 for Linux (Omarchy / Arch local installer)
=========================================================

This archive is a per-user install of Vamp Sync for Linux with X11 and
Hyprland Wayland support. It installs under ~/.local and does not require root.

Requirements on Arch / Omarchy:
  python-gobject gtk3 ffmpeg openssl libssl.so=3-64 qrencode iproute2 librsvg wayland
  libxkbcommon libx11 libxcb libxfixes avahi (for LAN discovery) wl-clipboard
  (optional clipboard on Wayland) gtk3 provides gtk-launch (optional app
  launching) and libayatana-appindicator is optional for the Wayland tray icon.
Install missing packages with:
  sudo pacman -S --needed python-gobject gtk3 ffmpeg openssl libssl.so=3-64 qrencode iproute2 librsvg wayland libxkbcommon libx11 libxcb libxfixes avahi wl-clipboard

Install:
  1. Extract this whole archive.
  2. Open a terminal in the extracted folder and run:
       ./install.sh
     (Or: VAMP_LAUNCH=1 ./install.sh to open the panel immediately.)
  3. Open "Vamp Sync" from the app menu, or run: vamp-sync

How to host:
  - In the panel click "Start host"; choose Local Wi-Fi or Tailscale if you
    use it. The QR code and host fingerprint appear once the host is ready.
  - In Vamp Control or Vamp Stream on your phone/Mac, select this host, compare
    the complete fingerprints on both devices, and approve the pending device
    in the panel or terminal only after they match.
  - "Remote control" must be on to send pointer/keyboard and window commands;
    leave it off for View Only.
  - On Hyprland (Omarchy), desktop and app-window streaming work natively in a
    Wayland session, including multiple monitors, Show All Displays secondary
    streams, rotated outputs, clipboard sharing, and a tray icon. Other Wayland
    compositors require an X11/Xorg session (reported as one combined desktop).
  - The panel has switches for Remote control and Clipboard sharing. App launch
    allow-listing is configured from the command line with --app.
  - Older clients that send an unsealed token are refused by default; start the
    terminal host with --allow-legacy-clients only if you need one and accept
    the weaker token protection.

Optional terminal mode (no panel window, console approval):
  ~/.local/lib/vamp-sync/vamp-sync-linux --bind 192.168.1.20 --discover --control
  Add --clipboard for plaintext clipboard sharing (uses wl-clipboard on Wayland
  or xclip on X11). Add --app 'desktop-id,app-id,Name' to allow launching an app.
  Run with --help for all flags.

Security:
  - Use only a trusted LAN or a private Tailscale network. Never forward ports
    9471-9473 at the router.
  - The host is sealed-token only: current Vamp Control/Stream builds perform
    the signed key exchange. Very old apps that send a plaintext token are
    refused.
  - Pairing approval always requires the exact full fingerprint. There is no
    automatic approval.

Logs and diagnostics:
  Panel log: ~/.local/state/vamp-sync-linux/launch.log
  Diagnostics: click "Export diagnostics..." in the panel settings, or type
  diagnose in the terminal console. Reports contain fixed event codes and
  exclude keys, fingerprints, input text, and captured content.

Uninstall:
  rm -rf ~/.local/lib/vamp-sync ~/.local/bin/vamp-sync \
    ~/.local/share/applications/app.thevamp.SyncLinux.desktop \
    ~/.local/share/icons/hicolor/128x128/apps/vamp-sync.png \
    ~/.local/share/icons/hicolor/256x256/apps/vamp-sync.png
  (Keep ~/.config/vamp-sync-linux if you want to preserve pairings.)

The software is distributed under the Apache License 2.0.
