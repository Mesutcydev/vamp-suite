# Prompt for a coding agent

Paste this into Codex, Claude Code or similar, from the root of `vamp-suite`, with this handoff folder copied to `design/vamp-sync-menu-handoff/`.

---

Restyle the Vamp Sync menu bar panel to match `design/vamp-sync-menu-handoff/README.md` and the two images in its `reference/` folder.

- Follow `AGENTS.md`. Do not touch pairing, trust, replay, session-ID, terminal-ID or transport code. Never approve a pairing.
- Change only the panel UI in `Sources/HostApp/VampMiniHostApp.swift` (the `VampSyncCompanion*` views, `VampSyncCompanionDesign`, `VampSyncCompanionPalette`, and the popover setup in `VampMiniHostAppDelegate`). Add `design/vamp-sync-menu-handoff/VampSyncMenuStyle.swift` to the `VampMiniHost` and `VampSyncAppStore` targets (via `project.yml`) and build the new panel from its components.
- Keep every existing action reachable, using the "Where things move" table. Keep the approval flow's behaviour exactly; show the complete fingerprint.
- Keep light, dark and System appearance working with the token table.
- Keep `NSPopover` unless told otherwise.
- Build the `VampMiniHost` scheme and run the existing tests. Then work through the acceptance checklist in the README and report each item as done, not done, or not checked.
- Commit on a new branch with a short message. Do not push, package, notarize or release.
