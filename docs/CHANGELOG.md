# Changelog

## Unreleased

These entries describe work on `main` through `c9c779e`, which holds the November 30, 2026 review fixes. The build version is `2.1.0`, bumped on November 30, 2026 so that a new install can be told apart from the September `2.0.0` build; no tag exists and this heading does not assert a published release. Hosted CI passed for `c9c779e`. See the [session handoff](SESSION-HANDOFF.md) for current evidence.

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
