# Changelog

## Unreleased

These entries describe work on `main` through `14cbfe3`. The build version remains `2.0.0`; this heading does not assert a published release or passing hosted CI. See the [session handoff](SESSION-HANDOFF.md) for current evidence.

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
