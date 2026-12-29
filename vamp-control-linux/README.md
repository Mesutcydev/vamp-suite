# Vamp Control for Linux

A native Linux client for [Vamp Control](https://thevamp.app): discover Macs running
**Vamp Sync** on your LAN or tailnet, verify their fingerprint, view their screen, and
control their pointer and keyboard.

It is built for **Omarchy** (Arch Linux + Hyprland, Wayland-first), so it does not depend
on X11, GTK, Qt, or WebKit. A small static Go engine runs on `127.0.0.1` and the interface
opens in a chromeless Chromium window.

## Features

- Local discovery of Vamp hosts on `_screenharbor._tcp.local` (pure Go mDNS, no Avahi needed)
- Manual add by IP, hostname, or Tailscale MagicDNS (`192.168.1.20:9471`, `mac-m4.ts.net:9473`)
- Fingerprint verification before first pairing; trusted Macs are remembered with `0600` state in `~/.config/vamp-control-linux`
- The existing Vamp transport: ECDH key exchange, HKDF-sealed session key, TLS-PSK signaling, authenticated control envelopes
- Live screen stream: the browser decodes the host's H.264 itself (WebCodecs); `ffmpeg` and MJPEG take over where that is missing
- Automatic reconnect after a dropped connection, and one running copy per user
- Mouse, wheel, and keyboard with macOS virtual keycodes, Mac modifier shortcuts, and a Keys panel
- Plain-text clipboard both ways, quality presets (Fast / Balanced / Quality / Ultra), multi-display switching, View only, fullscreen
- No listening ports beyond loopback; no accounts, relays, or telemetry

## Requirements

| Package | Why |
| --- | --- |
| `openssl` (OpenSSL 3.x) | TLS-PSK signaling; LibreSSL's `s_client` does not support PSK |
| `ffmpeg` | Decodes the stream when the browser cannot |
| Chromium-family browser | App window (`chromium` ships with Omarchy; Chrome, Brave, Edge, Vivaldi also work) |
| `go` 1.24+ | Only to build from source |

```bash
sudo pacman -S --needed go openssl ffmpeg chromium
```

## Build and run

```bash
cd vamp-control-linux
go build -trimpath -ldflags "-s -w" -o vamp-control-linux .
./vamp-control-linux            # opens the app window
```

Install for your user (binary, menu entry, icon):

```bash
./packaging/install.sh          # ~/.local/bin/vamp-control + app menu entry
./packaging/install.sh --uninstall
```

Run headless or print the interface URL:

```bash
./vamp-control-linux --no-open --print-url
./vamp-control-linux --browser default   # use the default browser instead of an app window
```

Flags: `-port` (default picks a free loopback port), `-state-dir`,
`-name` (label shown in the Mac's approval prompt), `-no-discovery`,
`-browser auto|app|default`, `-no-open`, `-print-url`, `-version`.
`VAMP_BROWSER`, `CHROME_PATH`, or `CHROMIUM_PATH` can point at a specific Chromium binary.

For cross-compiled static release archives (binary, installer, desktop entry, icon,
README) for both `linux/arm64` and `linux/amd64`:

```bash
./packaging/build-release.sh        # writes dist/*.tar.gz and dist/SHA256SUMS
```

For a single one-click handoff zip for Omarchy/Arch (both binaries, a clickable
`Install Vamp Control.desktop`, `install-and-run.sh`, icon, and short README):

```bash
./packaging/build-handoff-zip.sh    # writes dist/vamp-control-linux-<version>-handoff.zip
```

## Connect to a Mac

1. Open **Vamp Sync** on the Mac (LAN or Tailscale reachable). No ports are forwarded.
2. Start Vamp Control on Linux. Macs on the same LAN appear under **Macs**.
3. Click **Verify** on a new Mac. Compare the fingerprint shown on Linux with the one in
   Vamp Sync on the Mac (or the Mac's approval prompt) and confirm.
4. Approve the Linux device on the Mac when Vamp Sync asks. Trusted Macs then connect
   without a prompt; their card shows **Ready**.
5. Click the remote screen once so keyboard input goes to the Mac. Toggle **View only**
   to stop sending mouse and keyboard input. **Disconnect** ends the session cleanly.

If discovery is blocked on your network, add the Mac manually with its LAN address
(`192.168.1.20` or `192.168.1.20:9471`) or its Tailscale name. Use only a LAN or a
private tailnet — do not expose host ports at the router.

## How it works

```
┌──────────────────────── Linux desktop / Omarchy ───────────────────────┐
│  vamp-control (Go, static)                  Chromium --app window       │
│  ┌───────────────────────────────────┐      ┌────────────────────────┐  │
│  │ mDNS browse · pairing · engine    │◄────►│ web UI (embedded)      │  │
│  │ TLS-PSK signaling (openssl)       │ HTTP │ <canvas> /stream.h264  │  │
│  │ data channel · input/auth · pings │ SSE  │ pointer/keyboard → API │  │
│  └──────────────┬────────────────────┘      └────────────────────────┘  │
└─────────────────┼──────────────────────────────────────────────────────┘
                  │ Vamp protocol: 9471/9473 signaling, 9472 sealed data
             Mac running Vamp Sync
```

- The interface is served on `127.0.0.1:<free port>` and opened with a per-launch
  token; the token is exchanged for an HttpOnly session cookie. Only loopback clients
  can reach the engine.
- Video: the data channel's `video` frames (34-byte VF header + AVCC H.264) are converted
  to Annex-B and served to the page at `/stream.h264`, behind the same session cookie as
  the rest of the interface. If the browser cannot decode it, the page asks for
  `/stream.mjpg` instead and the frames go through `ffmpeg`.
- Input: pointer coordinates are mapped from the page through the stream/capture
  rectangle to the Mac's logical display space; keyboard uses macOS virtual keycodes.
- State (device identity, trusted Macs, optional browser profile) lives in
  `~/.config/vamp-control-linux` (or `$XDG_CONFIG_HOME/vamp-control-linux`).
- Pure Go mDNS: active unicast (QU) queries on an ephemeral socket, plus a best-effort
  listener on 5353. This avoids an Avahi dependency on minimal Arch installs.

## On Omarchy / Hyprland

- The Chromium window is launched with `--app=`, `--class=vamp-control`, and its own
  profile, so Hyprland treats it as a normal native window. Add rules on class
  `vamp-control` if you want it always on a workspace or floated.
- `packaging/install.sh` installs the app-menu entry, which starts the engine and the
  window together; closing the window stops the engine.
- No XWayland-specific code is used. `xdg-open` fallback works for `--browser default`.

## Verification status

Tested end-to-end on the development machine against a live **Vamp Sync** host:
discovery found both advertised Macs, fingerprint verification and host pairing
succeeded, a 1920×1080 stream decoded at ~24–25 fps with 1–2 ms ping RTT, pointer
mapping landed within 0.2 pt on the host, View only blocked input, and Disconnect
returned to the host list. `go vet`, unit tests, and `CGO_ENABLED=0` cross-compiles
for `linux/amd64` and `linux/arm64` pass.

Version 0.2.0 was tested against Vamp Sync for Linux 0.3.2 on an X11 desktop: pairing,
native video, the MJPEG fallback, pointer, keyboard, clipboard, and automatic reconnect.

Not yet verified in this pass: running the Linux binary on a physical Omarchy desktop
(only the shared Go code and cross-builds were exercised here). Host-side service
restarts on the current macOS beta (for example changing quality) can leave the host's
capture idle; reconnecting starts a fresh session.

## Scope and limitations

- Controls Mac hosts running Vamp Sync. It is not a Linux host — see
  [`vamp-sync-linux`](../vamp-sync-linux/README.md) for that.
- There is no audio, HDR, or H.265 support.
- Clipboard is plain text only. Remote Unlock, file transfer, Terminal Mode, and app
  streaming are not included.
- The host must accept input (Vamp Sync's Store/View Only edition rejects remote input).
- `openssl` 3.x and `ffmpeg` must be on `PATH`.

## Packaging notes

`packaging/vamp-control.desktop` and `packaging/vamp-control.svg` are the desktop entry
and icon installed by `install.sh`. License: Apache-2.0 (repository root `LICENSE`).
