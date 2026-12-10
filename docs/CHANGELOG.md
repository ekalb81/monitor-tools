# Changelog

## Unreleased

These entries describe work on `main` from the initial implementation through the November 30, 2026 `2.1.0` fixes (`c9c779e`–`ad5b6b3`), the December 9 saved-serial fallback (`d012555`), and the December 10, 2026 `2.1.1` review remediation wave. The build version is `2.1.1`; no tag exists and this heading does not assert a published release. See the [session handoff](SESSION-HANDOFF.md) for current validation status.

### Added

- Per-user setup executable with monitor identification, named computers, guided return tests, and configuration backups.
- Tray profiles, individual-screen switching, custom hotkeys, optional sign-in startup, and supported brightness/volume scenes.
- Stable monitor bindings, diagnostic exports, repair/uninstall support, and nine automated visual integration fixtures.
- Persistent C# worker for tray commands, lightweight discovery, and active monitor/GPU topology metadata.

### Changed

- Tray commands no longer launch PowerShell and compile interop each time. Saves and diagnostics run asynchronously; queued switches take priority over waiting scans.
- Repeated scans are combined. Worker timeouts/crashes cancel pending requests without replaying unanswered switches.
- Setup and command-line return tests continue using the PowerShell engine.

### Fixed

- Documented and preserved the tested G60SD HDMI `0x05` mapping instead of assuming standard HDMI 1 works on that desk.
- Cleared legacy shortcut bindings before handoff and added bounded hotkey conflict retries.
- Prevented an installation from overwriting profiles changed while setup was open.
- Stopped the installed tray and worker by exact paths, handling process-exit races while retaining genuine failures.
- Redacted known diagnostic identifiers case-insensitively while retaining anonymous monitor/profile relationships.
- A profile no longer fails with "Monitor target ... was not found" when a monitor starts reporting a different EDID product code, as some Samsung G60SD monitors did on December 9, 2026. Both engines fall back to the monitor's saved EDID serial and model when exactly one connected monitor matches and its current ID is not bound to another saved entry.

### Review fixes (December 10, 2026 — 2.1.1)

Fixed:

- **Canonical hotkeys (`H1`):** Top-level `hotkeys` is now the sole canonical write location; `Install.ps1`, Setup, and the tray profile editor promote legacy `settings.hotkeys` only when top-level `hotkeys` is absent and remove `settings.hotkeys` on save or disable.
- **Filtered serial fallback and duplicate-target rejection (`H2`, `M10`):** Both engines now honor saved-serial fallback during single-monitor filtering (`-MonitorId` / `filterMonitorId`), fail closed on ambiguity, and reject duplicate resolved `(StableId, VcpCode)` assignments within a profile before any VCP read or write.
- **Serial rebind prompt and schema-2 legacy support (`H3`, `M5`):** Setup explicitly prompts to rebind unique `edid-serial` matches (populating row controls and resetting calibration) and install-time preview retains eligible serial-fallback entries; interactive `Install.ps1` now authors `StableId` keys and `monitors` metadata (failing closed on `ambiguous`), while Setup preserves legacy position loading when `monitors` and `id-...` keys are absent.
- **Repair manifest and launcher safety (`H4`, `L6`, `D1`):** `Repair.ps1` validates `$manifest.product`, rejects manifest path traversal, properly escapes `--repair-target`, and refuses to launch `Setup.exe` unless verified in `install-manifest.json`; `Run-Profile.ps1` defaults `last-error.log` to `%LOCALAPPDATA%\Monitor Tools\logs\last-error.log` (honoring `MONITOR_TOOLS_LOG_DIRECTORY`).
- **Setup UI and installer hardening (`M6`, `M8`, `L1`, `L6`):** `SetupWindow.InputFromScene` returns `null` for input-less scenes, elevated `Setup.exe` skips launching an elevated tray and guides the user to the Start Menu, `SetupWindow.Quote` escapes trailing backslashes, `Install.ps1` fixes the `CurrentInputName` column, normalizes mutex names, and checks root reparse points inside the deployment lock, and `Install-ProfileHotkeys.ps1` guards `-WhatIf` folder creation and releases COM objects.
- **Tray concurrency, safety, and menu polish (`M9`, `L5`, `L7`):** Added `expectedConfigHash` optimistic concurrency checking under the worker configuration mutex, isolated save vs. switch pending state, guarded `ShowEditor()` against concurrent commands, preserved synchronous load/hotkey errors in `recent`, protected shutdown `ScheduleRescan()`, passed live inventory IDs to `ProfileEditor`, added null/ASCII-digit guards in `HotkeyWindow.TryParse`, formatted completion summaries in `recent`, and deferred `ContextMenuStrip` swaps while open.
- **Cross-engine input validation, display enumeration, and diagnostics (`M7`, `M12`, `L2`, `L3`, `L5`):** Aligned strict decimal (`0`–`255`, 1–3 ASCII digits, no `+`), hex/alias, and `0`–`100` percentage parsing (`NumberStyles.None`, `InvariantCulture`) across both engines, validators, Setup, and tray; normalized tray JSON maps and enforced absolute `config-path.txt`; filtered `EnumDisplayDevices` for `DISPLAY_DEVICE_ACTIVE` by per-`HMONITOR` slot; hardened `Switch-MonitorInput.ps1` capability parsing, `EnumDisplayMonitors` error checks, and target parsing; added `InvariantCulture` log timestamps and locked-file tolerance; and expanded `Export-Diagnostics.ps1` sensitive-key patterns (`adapterluid`, `adapterpath`, `monitorpath`) and recursive secret collection.
- **Worker client transport (`L4`):** Keyed `WorkerClient` `list` coalescing by `(includeCapabilities, includeCurrentInput)`, handled `\r\n` split across 4096-char read chunks, and preserved stderr on truncated mid-line EOF.

Added and changed:

- **Packaging, manifests, CI, and parity (`M11`, `L7`, `A1`, `D1`, `R1`):** Embedded versioned Windows 10/11 application manifests (`app/tray.manifest`, `app/worker.manifest`, `installer/setup.manifest`), enforced git-tracked source checks in `Build-Setup.ps1`, bumped `VERSION` to `2.1.1`, added root `GPL-3.0` `LICENSE`, added `Check-Documentation.ps1` to CI, expanded cross-engine parity and worker-log redaction tests (shared `MonitorTools.Engine.dll` consolidation remains deferred), cleaned up stale September 2026 `dist/` binaries, and updated `README.md`, `docs/CONFIGURATION.md`, `docs/CHANGELOG.md`, and `docs/SESSION-HANDOFF.md`.

### Review fixes (November 30, 2026)

Fixed:

- The worker failed every request when its parent had a UTF-8 console or system code page, because .NET Framework sends a byte-order mark ahead of the first request. This was the hosted `TestProductionTransport` failure. The worker now ignores it, and the worker suites also run under code page 65001.
- A worker that exited while idle is replaced before the next request is written instead of failing that request.
- The compiled engine now accepts an uppercase `0X` hex prefix, matching the PowerShell engine and both validators.
- Setup no longer drops saved `this-pc`/`other-pc` settings for monitors (saved by physical ID) that it does not detect, and the install-time preview skips those monitors with a warning instead of failing. Setup no longer overwrites profiles saved from the tray while its window was open, and stops instead of starting from scratch when the saved profile file cannot be read.
- Setup and the installer now choose the existing profile file by one shared precedence.
- Upgrades keep existing hotkeys and add the defaults only when none exist. Repair never changes hotkeys. Unattended keep-profile upgrades keep the sign-in startup setting.
- Install checks that can fail now run before the tray is stopped. The tray is restarted after a rollback, a Repair, or a script upgrade if it had been running, but not after a failed rollback or from an elevated setup. Existing sign-in startup counts only when it points at this installation.
- An install interrupted between its directory moves is recovered on the next run. Stale staging and rollback directories that belong to the installation are swept once it passes manifest verification, uninstall removes them, and a cleanup failure no longer reports a successful install as failed.
- The profile editor refuses rows with settings but no name or monitor, new profiles whose rows name no monitor, unparseable hotkeys, and duplicate key combinations. It keeps the whole-desk calibration record unless the tested profiles' assignments changed.
- The editor and the diagnostics dialog can no longer be opened twice.
- A flaky engine test that identified its operation log by file-name order.

Changed:

- Configuration saves keep the newest 20 timestamped backups. `Uninstall.ps1 -RemoveConfiguration` also removes those backups and `.legacy-*.bak` copies.
- The installer payload is built from git-tracked files and no longer includes `tests/`, `AGENTS.md`, or the unused `app/Invoke-TrayCommand.ps1`, which was deleted. Upgrades remove files a newer version no longer ships.
- The setup manifest version is stamped from `VERSION`.
- Unexpected tray errors are logged to `tray-error.log`; a startup failure names that file instead of exiting silently.
- Visual tests detect a font-smoothing setting that differs from the ClearType baselines. Local runs then check layout and skip the pixel comparison; CI always compares and, on failure, leads with the font-smoothing difference.
- CI uses `actions/checkout@v7` and `actions/upload-artifact@v7`.

Added:

- `.gitattributes`, a schema-2 example with `examples/README.md`, and maintenance scripts under `tools/`.

Not changed:

- Scene write order (input, then brightness, then volume). The right order depends on the monitor and no scene has been tested on hardware; see the [configuration reference](CONFIGURATION.md).
