# Handoff: Vamp Sync menu panel redesign

Bring the Vamp Sync menu bar panel in line with the new thevamp.app design (direction C, "Menu bar object").
Target look: `reference/target-panel-closeup.jpg` and `reference/target-panel-with-menubar.jpg`.

- Repo: `Mesutcydev/vamp-suite` (read at commit `c4aa6c6`, 5 Dec 2026)
- File to change: `Sources/HostApp/VampMiniHostApp.swift` (scheme `VampMiniHost`, App Store scheme `VampSyncAppStore`)
- Reference code in this zip: `VampSyncMenuStyle.swift` (tokens + components + preview, not wired to app state)
- Tokens: `tokens.json`
- Prompt for a coding agent: `AGENT_PROMPT.md`

## Before and after

**Before:** a 420 pt NSPopover with a crest wordmark (Luminari), a subtitle, a status pill and a close button, then a scrolling stack of rounded "surface" cards (status, pairing with network picker, access/permissions, devices) and a material footer with Start/Stop and an ellipsis menu. Crimson accent.

**After:** a 320 pt panel that reads like a native macOS menu. One flat warm-white sheet, rows separated by hairlines, no cards, no crimson. Top to bottom:

1. Header row: **Vamp Sync** (semibold) on the left, status dot + label on the right.
2. Hairline.
3. Info rows: **Network** → `Local Wi-Fi` / `Tailscale`; **Paired devices** → count.
4. Hairline.
5. Pair section: QR tile on the left; **Pair a device**, one line of help, and this Mac's fingerprint in mono on the right.
6. Hairline.
7. **Settings…** row.

Everything the current panel can do stays reachable (see "Where things move"). This is a visual and layout change, not a feature cut.

## Layout spec (points)

| Element | Value |
| --- | --- |
| Panel width | 320 (was 420; `VampSyncCompanionDesign.width`) |
| Panel inner padding | 8 all sides |
| Panel corner radius | 12 (NSPopover draws its own; see "Container") |
| Header row | padding 10 v / 12 h; title 14 semibold; status 12 mono medium |
| Info / Settings rows | padding 8 v / 12 h; label 14 regular primary; value 14 regular secondary, trailing |
| Row hover (clickable rows) | fill `rowHover`, radius 6, full row width inside the 8 pt panel padding |
| Hairline | 1 pt `divider`, horizontal inset 8, 2 pt space above and below |
| Pair section | padding 12; HStack spacing 14, centred vertically |
| QR tile | 92 × 92 code, 6 pt white padding (104 total), radius 6 |
| Pair title | 14 semibold |
| Pair help text | 13 regular, secondary, line spacing ~1.4 (≈ 5 pt extra) |
| Fingerprint | 13 mono semibold, primary, chunks of 4 separated by a space |
| Status dot | 8 pt circle `live` |
| Gap title → help → fingerprint | 6 |

The panel height follows its content, as it does today (`sizingOptions = [.preferredContentSize]`). With no approval pending and the host Ready, it is about 300 pt tall and should not need to scroll.

## Colors

Light values are measured from the design. Dark values are proposed so the panel keeps working with the existing Appearance setting (System / Light / Dark); please check them on device.

| Token | Light | Dark | Use |
| --- | --- | --- | --- |
| `panel` | `#F4F3F0` | `#1F1F1E` | sheet background |
| `primary` | `#1B1B1B` | `#F2F0EB` | titles, labels, fingerprint |
| `secondary` | `#55534E` | `#A8A49C` | values, help text, Settings… |
| `divider` | `#DCDAD5` | `#34332F` | hairlines |
| `rowHover` | `#1B1B1B` @ 6% | `#FFFFFF` @ 7% | clickable row hover/pressed |
| `live` | `#2BD96B` | `#2BD96B` | status dot when Ready / Connected / Live |
| `liveInk` | `#1D6B3C` | `#5EE592` | status label text in those states |
| `attention` | `#F5B014` | `#F5B014` | dot when Setup needed / approval pending |
| `attentionInk` | `#8A5A00` | `#FFCB52` | that label's text |
| `idle` | `#A9A6A0` | `#6E6B66` | dot when Offline / Starting |
| `qrTile` | `#FFFFFF` | `#FFFFFF` | QR background (keep white in dark mode so it scans) |
| `actionFill` | `#1B1B1B` | `#F2F0EB` | the single primary button (Approve) |
| `actionInk` | `#F2F0EB` | `#1B1B1B` | its label |

All text pairs above are 4.5:1 or better on `panel` in their appearance (secondary on light panel is about 7:1).
The crimson accent (`palette.crimson`, `crimsonInk`) is retired in this panel.

## Type

The design was drawn with Geist / Geist Mono. For a native menu, use **SF Pro** (`.system`) and **SF Mono** (`.system(design: .monospaced)`); the sizes and weights above already match. If you want the exact site look, Geist and Geist Mono are SIL OFL fonts and can be bundled; then register them and swap the two font helpers in `VampSyncMenuStyle.swift`. Drop `vampSyncWordmarkFont` (Luminari) from this panel.

## Status label by state

Keep `VampSyncCompanionState`. Only the presentation changes.

| State | Label | Dot | Label ink |
| --- | --- | --- | --- |
| `.ready` | Ready | `live` | `liveInk` |
| `.connected` | Connected | `live` | `liveInk` |
| `.streaming` | Live | `live` | `liveInk` |
| `.starting` | Starting | `idle` | `secondary` |
| `.stopped` | Offline | `idle` | `secondary` |
| `.permissionMissing`, `.error` | Setup needed | `attention` | `attentionInk` |

## Where things move

| Today | New home |
| --- | --- |
| Header crest, subtitle, close (×) button | Removed. Header is "Vamp Sync" + status. The popover is `.transient`, so a click outside closes it; keep Esc closing it (`cancelOperation`). |
| `VampSyncCompanionStatusCard` (shown when not Ready) | One extra row directly under the header hairline, same row style: e.g. `Live · 60 fps · Tailscale` with a trailing text button **Stop**; `Offline` with **Start**; `Setup needed` with **Fix** (opens the Access page). Keep the legacy-token warning as a second line in `attentionInk`. |
| Pairing card network picker (Local Wi-Fi / Tailscale) | The **Network** row. Click opens a native `Menu` with the two choices; Tailscale disabled when `tailscaleAvailable == false`, as today. |
| Pairing card copy buttons (link, address) | Right-click / context menu on the QR tile and on the Pair section: **Copy pairing link**, **Copy address**, **Copy fingerprint**. Keep the existing "Copied" feedback, shown in place of the help line for ~1.5 s. |
| `VampSyncCompanionDevicesCard` (trusted / revoked list, revoke, pair again) | The **Paired devices** row. Click pushes an in-panel page (back chevron + "Paired devices" title, same row style) with the existing list and actions. Revoke keeps its confirmation. |
| `VampSyncCompanionAccessCard` (permissions, Terminal Mode, remote unlock) | Pushed page **Access**, opened from the Settings menu and from the **Fix** button. |
| `VampSyncWebsiteEditionCard` (App Store build) | A row above Settings…: **Compare editions** (secondary text, opens `VampProductLinks.syncEditions`). App Store build only. |
| Footer: Start/Stop host, ellipsis menu, build label, "Private connection · no relay" | **Settings…** row opens the existing footer `Menu` content unchanged, with Start/Stop host and **Access…** added at the top and the build label (`v… · build … · N trusted`) as a disabled first item. The "no relay" line is dropped from the panel (it now lives on the website). |

## Pairing approval (must keep its safety properties)

When `environment.pendingTrustPrompt != nil`, show the approval block at the very top, above the header hairline, and hide the Pair section until it is resolved:

- Title: **Verify {displayName}** (14 semibold). Help: "Wants to connect to this Mac. Nothing is shared until you approve." (13 secondary).
- The **complete** fingerprint, never truncated: 4 columns of 4-character mono chunks, 15 pt semibold, each chunk on a `rowHover`-filled radius-6 tile. The website mock shows three chunks for illustration only; the app must show every chunk, as it does today.
- Keep the line "Compare this complete fingerprint with the one shown on the device through a separate trusted channel."
- Buttons, full width, side by side, 32 pt tall, radius 8: **Reject** (quiet: `rowHover` fill, `primary` ink) and **Approve** (`actionFill` / `actionInk`). Keep `resolveTrustPrompt(approved:matchingFingerprint:)` exactly as it is, including the id guard.
- Header status shows **Approval needed** with the `attention` dot while the prompt is pending.
- Keep `popover.behavior = .semitransient` while a prompt is pending and the auto-open on prompt (existing `trustPromptObserver`).

Per `AGENTS.md`: do not weaken pairing, replay, session-ID or terminal-ID checks, and never auto-approve.

## Container

Lowest-risk path: keep `NSPopover` and its arrow; set the hosting view's background to `panel` and remove the material/gradient background (`VampSyncCompanionBackground`). The 12 pt radius and shadow then come from the popover.

Optional, closer to the mock: replace the popover with a borderless `NSPanel` positioned under the status item (no arrow, 12 pt radius, shadow `0 18 40` at 35% black). Only do this if you also keep: click-outside to close, Esc to close, staying open while an approval is pending, and VoiceOver focus moving into the panel on open.

## Motion (small, optional)

- Status dot: while Ready, a soft ring pulse (scale 1 → 2.1, opacity 0.6 → 0, 1.8 s, ease-out, repeating). Off when `accessibilityReduceMotion` is on, and off in every other state.
- Menu bar icon: keep `VampSyncMenuBarStatusDotView` as is. While an approval is pending it may pulse in `attention`, also off with Reduce Motion.
- No other animation in the panel. Native popover open/close is enough.

## Accessibility

- Header: "Vamp Sync" has `.isHeader`; status is read as "Status, Ready".
- Clickable rows are real `Button`s (plain style) with full-row hit areas, at least 28 pt tall (menu-row height), keyboard focusable.
- QR keeps the existing accessibility label; the fingerprint is one element with `accessibilityValue` = the full fingerprint, as today.
- All text sizes are fixed points as in a native menu; check the panel still fits with the larger "Display: Larger Text" setting.

## Acceptance checklist

- [ ] Panel is 320 pt wide; Ready state shows header, two info rows, Pair section, Settings… and nothing else.
- [ ] Light and dark appearance both match the token table; System follows the Mac.
- [ ] Every status state shows the right label, dot and (when not Ready) the extra status row with its action.
- [ ] Network switching, all copy actions, device list, revoke (with confirmation), pair again, permissions, Terminal Mode, remote unlock, legacy-client toggle, updates, appearance, links and Quit are all still reachable.
- [ ] Approval shows the full fingerprint, Reject and Approve, stays open, and still auto-opens.
- [ ] Reduce Motion stops the dot pulse.
- [ ] App Store build (`VAMP_APP_STORE`) shows the Compare editions row and its View Only wording where it appears today.
- [ ] Existing tests pass; no change to pairing, trust or transport code.
