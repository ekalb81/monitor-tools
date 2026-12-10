# Profiles and monitor identity

Installed configuration lives outside the application directory. `config-path.txt` at the application root points to it; the default pointer is `%LOCALAPPDATA%\Monitor Tools\app\config-path.txt`. The tray and worker executables are in a separate `app\` subdirectory of that root. Source checkouts fall back to `monitor-profiles.json`. Scripts also accept `-ConfigPath`.

The original format remains readable. Its `left`, `center`, `right`, numeric indexes, and `position-N` keys depend on the current desktop arrangement. New setup binds assignments to discovered `id-...` monitor keys. If a saved `edid-serial` monitor's stable ID is missing (for instance after an EDID product-code change), switching falls back to a connected `edid-serial` monitor whose saved serial (and model, when recorded) matches—provided its live ID is not already bound in `monitors` and exactly one live monitor matches. `connection-fallback` monitors never use this fallback, and two or more matching live monitors fail closed as `ambiguous` before any writes. When Setup detects a missing `edid-serial` monitor with a unique live serial match (not colliding across detected displays), it prompts explicitly to rebind that saved entry to the new `StableId` and resets its calibration to `untested`; otherwise use **Identify** to rebind explicitly, and do not substitute a missing monitor by position without checking it.

## Schema 2

The following is illustrative: replace the monitor keys with IDs from your own inventory.

```json
{
  "schemaVersion": 2,
  "computers": { "this-pc": "Twingo", "other-pc": "Work" },
  "monitors": {
    "id-aabbccdd": {
      "label": "Left Samsung",
      "identityStatus": "edid-serial",
      "calibration": { "status": "untested" }
    }
  },
  "profiles": {
    "this-pc": { "id-aabbccdd": "0x05" },
    "other-pc": { "id-aabbccdd": "displayport1" },
    "evening": {
      "id-aabbccdd": { "input": "0x05", "brightness": 30, "volume": 20 }
    }
  },
  "hotkeys": { "this-pc": "Ctrl+Alt+1", "other-pc": "Ctrl+Alt+2" }
}
```

- Profile names use 1–64 letters, digits, hyphens, or underscores, beginning with a letter or digit.
- An omitted monitor is unchanged. This makes mixed-computer and single-screen profiles possible.
- Assignments may be an input name/raw code, or an object containing `input`, `brightness`, and/or `volume`.
- Input values accept aliases (`vga1`, `dvi1`, `dvi2`, `dp1`, `dp2`, `displayport`, `displayport1`, `displayport2`, `hdmi`, `hdmi1`, `hdmi2`), hexadecimal codes (`0x00`–`0xFF`, `0x` or `0X`), or strict decimal codes (`0`–`255`, 1–3 ASCII digits with no `+` sign or surrounding whitespace in config files).
- Brightness and volume are strict integer percentages, `0`–`100` (ASCII digits only, no `+` sign or whitespace). They require readable, supported VCP controls; values are normalized to the reported range.
- Top-level `hotkeys` is the single canonical location for keyboard shortcuts. Readers fall back to legacy `settings.hotkeys` only when top-level `hotkeys` is completely absent (so an empty `{}` at top-level `hotkeys` disables hotkeys). Saving from Setup, `Install.ps1`, or the tray editor promotes legacy `settings.hotkeys` when needed and removes `settings.hotkeys` so disabling hotkeys never leaves a stale copy behind.
- Within a scene, both engines write the input first, then brightness, then volume. This order is untested on hardware. A monitor that stops answering DDC/CI on the link it just left would accept the input change and then report the brightness or volume write as a partial failure. Writing those settings first is not a safe default either, because a monitor that stores picture settings per input would apply them to the input being left. Test a scene visibly on your desk before relying on it, and keep input-only profiles if it misbehaves.
- `0x05` is a visually tested HDMI mapping on the documented G60SD desk, not a general HDMI standard.
- Calibration records describe earlier visual observations, not live monitor state. Changing ports, inputs, or bindings requires another test.
- Unknown future schema versions are rejected to avoid silently discarding newer settings.

Identity status is `edid-serial` when usable EDID serial material exists, `connection-fallback` otherwise, or `ambiguous` when IDs collide. Ambiguous targets fail closed, including when two or more live displays match a saved-serial fallback or when filtered single-monitor switching (`-MonitorId` / `filterMonitorId`) hits an ambiguous serial fallback. GPU topology metadata supplements discovery and does not replace the stable ID.

Both engines validate configuration before applying a profile, and reject any profile whose resolved targets assign the same `(StableId, VcpCode)` pair more than once (for example via overlapping `all`, position/index, `StableId`, or saved-serial targets) before performing any VCP read or write; distinct VCP codes on the same monitor (such as `input` and `brightness`) remain valid. Editor saves preserve unknown metadata, use the shared configuration mutex, and atomically replace the file with a backup. When **Profiles and hotkeys** opens, the tray records the SHA-256 hash of the configuration file bytes (or `"absent"`) and sends it as `expectedConfigHash` on save; the worker verifies that hash under the configuration mutex before writing and rejects the save if the file changed while the editor was open. The editor refuses rows with settings but no profile name or monitor, new profiles whose rows name no monitor, unparseable hotkeys, and one key combination on two profiles. A profile that was already empty, or whose rows all leave their monitor unchanged, still saves. Setup records a hash of the profiles it read when its window opened and the installer refuses to continue if the file has changed since, including an edit saved from the tray in the meantime. Setup carries forward saved `this-pc`/`other-pc` assignments for `id-...` monitors it does not currently detect (legacy position keys are not carried forward, because positions are recomputed from the monitors present; legacy position keys still load in Setup when `monitors` and `id-...` profile keys are absent), and adds the default hotkeys only when no hotkeys exist. A profile that names an undetected monitor still fails closed when applied (unless uniquely matched by saved `edid-serial` fallback) until that monitor is back. Individual calibration and whole-profile calibration are separate records; neither proves the current picture or validates a newly introduced control backend.

## Diagnostics

```powershell
.\Export-Diagnostics.ps1 -OutputPath "$env:USERPROFILE\Desktop\monitor-diagnostics.json"
```

This reads inventory, configuration, and the latest 20 operation records. Device identifiers are omitted or consistently anonymized by default. `-IncludeCapabilities` requests the slower capability query; `-IncludeIdentifiers` includes device identifiers when needed for investigation. Review the file before sharing; it still contains your profile labels and error descriptions.

Operation records retain the newest 100 files for at most 30 days under `%LOCALAPPDATA%\Monitor Tools\logs`. They separate command acceptance from physical verification. Configuration saves retain timestamped backups beside the configuration file, named `<file>.<yyyyMMdd-HHmmss>-<32 hex digits>.bak`. Both savers keep the newest 20 of those and never remove other files, such as `.legacy-*.bak` migration copies or backups you named yourself. Backups contain the same monitor serials and device paths as the configuration.

Tray exports use the compiled worker and include available active GPU topology; identifier fields and known values in error text are redacted case-insensitively. The tray always exports anonymized identifiers; `-IncludeIdentifiers` is a command-line option. Background tray rescans omit current-input reads, while detailed diagnostics request them. The original PowerShell exporter remains available and uses its own script discovery path.
