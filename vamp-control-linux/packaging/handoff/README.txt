Vamp Control for Linux — Omarchy / Arch handoff
================================================

One-click setup:

  1. Extract this whole zip (right-click → Extract, or: unzip vamp-control-linux-*.zip).
  2. Open the extracted folder and double-click "Install Vamp Control".
     If your file manager asks, choose "Allow Launching" / "Trust and Launch".
     (Or open a terminal in this folder and run: sh install-and-run.sh)
  3. Vamp Control installs to ~/.local, adds an app-menu entry, and opens the window.

The installer picks the right binary for your machine (x86_64 or arm64), uses
OpenSSL 3 + ffmpeg, and can install missing ones with pacman (it will ask for
your password). Omarchy's Chromium is used for the app window; other Chromium-
family browsers work too.

Connect to a Mac:

  - The Mac must be running Vamp Sync and be reachable on the same LAN or your
    private tailnet (no router port forwarding).
  - Macs on the LAN show up under "Macs". Click Verify, compare the fingerprint
    with Vamp Sync on the Mac, then approve the Linux device on the Mac.
  - If discovery is blocked, add the Mac by IP or MagicDNS name
    (for example 192.168.1.20 or mac-m4.ts.net:9473).

After setup, start it any time from your app menu or by running: vamp-control
Your identity and trusted Macs live in ~/.config/vamp-control-linux.

Files in this folder:
  Install Vamp Control.desktop   double-click installer + launcher
  install-and-run.sh             the script behind it (also runs from a terminal)
  vamp-control-linux-amd64       static Linux binary for x86_64 PCs
  vamp-control-linux-arm64       static Linux binary for arm64 PCs
  vamp-control.desktop           app-menu entry installed by the script
  vamp-control.svg               app icon
