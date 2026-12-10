# Monitor Tools

Switch a Windows desk between computers using monitor input controls. Save whole-desk or mixed-computer profiles, use keyboard shortcuts, and adjust supported brightness/volume settings. Monitor Tools uses DDC/CI; it does **not** transfer keyboard, mouse, USB devices, or files.

## Install and calibrate

1. Build **Setup.exe** using the commands below. No release has been published yet; when a version is tagged, its installer and checksum appear on the [releases page](https://github.com/ekalb81/monitor-tools/releases).
2. Identify your monitors, name your computers, and choose the input connected to each computer.
3. Test each monitor individually. Confirm the input currently showing this computer, run the timed test, and confirm whether it switched away and returned. A skipped test remains unverified.
4. Choose hotkeys and optional startup at login, then install. Open **Monitor Tools** from the Start Menu to use the tray menu and manage profiles.

Setup installs for your Windows account without administrator access. Ordinary installation and discovery do not change inputs. **Choosing a calibration test does switch the selected monitor** and attempts to return after the countdown. Return is best-effort: keep the physical input selector available until both directions work.

The documented Samsung Odyssey G60SD desk uses HDMI **`0x05`**, rather than standard HDMI 1 (`0x11`). The compatibility catalog supplies candidate mappings; a successful Windows API call or capability report does not verify that the picture changed. Confirm the visible result on your own hardware.

Requirements: Windows PowerShell 5.1 and .NET Framework 4.5 or later (included on Windows 11). PowerShell 7 can run the scripts. Check that DDC/CI is enabled in the monitor menu. Cable, dock, adapter, and inactive-input support vary.

## Everyday use

The tray menu provides saved profiles and individual monitor controls. The profile editor supports custom names, hotkeys, and leaving selected monitors unchanged. Hotkeys are registered by the running tray app; registration conflicts are reported. Optional login startup keeps them available after signing in.

The editor refuses to save a row that has settings but no profile name or no monitor, a new profile whose rows name no monitor, a hotkey it cannot parse, or one key combination assigned to two profiles. It also records a snapshot hash of the configuration when opened and refuses to overwrite changes saved concurrently (reopen **Profiles and hotkeys** to load the latest file). Top-level `hotkeys` is the single canonical storage location; saving or disabling hotkeys clears any legacy `settings.hotkeys` copy. A row with a monitor and no input, brightness, or volume still means "leave that monitor unchanged". A monitor without a saved label is listed by its ID. Saving resets the whole-desk calibration record only when the assignments of the profiles it tested changed; hotkey and label edits keep it.

The tray keeps a compiled C# control worker running for your session. Profile switches no longer start PowerShell or compile interop code. Requests share a queue, with switches ahead of waiting background scans; repeated rescans are combined. Saving profiles and exporting diagnostics leave the tray responsive. A native call already in progress must finish or time out before another hardware command can run.

For a three-monitor desk, useful profiles include:

| Profile | Left | Center | Right |
| --- | --- | --- | --- |
| Personal | This computer | This computer | This computer |
| Work | Other computer | Other computer | Other computer |
| Split desk | Other computer | This computer | Other computer |
| Center only | Unchanged | Other computer | Unchanged |

New setup profiles use physical monitor IDs. If an `edid-serial` monitor's stable ID changes (for example, after an EDID product-code change), switching profiles—including single-monitor retries with `-MonitorId`—falls back to a connected `edid-serial` monitor with the same saved serial (and model, when recorded) when exactly one unbound monitor matches; duplicate matches fail closed as ambiguous before any writes. When Setup detects a unique `edid-serial` match for a missing saved monitor, it prompts explicitly to rebind the mapping (and resets calibration to untested) rather than silently reassigning displays. Older position-based profiles remain readable but depend on the current desktop arrangement.

## Commands

Run commands from the repository or installed application directory. In a source checkout, the checked-in `monitor-profiles.json` is the maintainer's Samsung G60SD desk mapping (`0x05` for HDMI): preview with `-WhatIf`, and pass `-ConfigPath` with your own file before applying a profile on other hardware. See [examples](examples/README.md). In PowerShell, add `-ExecutionPolicy Bypass -File` when invoking a script through `powershell.exe` if needed; this affects only that process.

```powershell
# Read-only inventory; inspect hardware IDs as structured objects.
.\Switch-MonitorInput.ps1 -List
.\Switch-MonitorInput.ps1 -List -PassThru | Format-List

# Validate assignments without sending input changes.
.\Other-PC.cmd -WhatIf
.\This-PC.cmd -WhatIf
.\Run-Profile.ps1 -Profile split-desk -WhatIf

# Apply profiles when ready to switch.
.\Other-PC.cmd
.\This-PC.cmd
.\Run-Profile.ps1 -Profile split-desk
```

Inputs accept `hdmi1`, `hdmi2`, `displayport1`, `displayport2`, `dvi1`, `dvi2`, `vga1`, a hexadecimal value (`0x00`–`0xFF`), or a strict decimal value from `0` to `255` (1–3 ASCII digits, no `+` sign). Targets accept a discovered `StableId`, current position/index, or `all`.

```powershell
# Example: substitute an ID from your inventory and inputs already identified.
.\Switch-MonitorInput.ps1 -TestMonitor id-from-your-inventory `
    -TestInput displayport1 -ReturnInput 0x05 -ReturnAfterSeconds 5 -PassThru

# After individual tests, test a whole desk with a known return profile.
.\Switch-MonitorInput.ps1 -TestProfile other-pc -ReturnProfile this-pc `
    -ReturnAfterSeconds 5 -PassThru

# Retry a profile only on a selected monitor.
.\Run-Profile.ps1 -Profile other-pc -MonitorId id-from-your-inventory

# Optional deep discovery (capability reports can be slow or inaccurate).
.\Switch-MonitorInput.ps1 -List -IncludeCapabilities
```

All assignments are checked before the first write, and duplicate resolved targets for the same monitor and control within one profile are rejected before any read or write. Hardware failures can still leave a partially applied profile. Results identify the monitor and distinguish accepted commands from physical verification. Concurrent switching requests are coordinated. Retries are bounded, and completed input changes are not automatically undone.

Use `-ConfigPath` for another configuration file. `-SaveCurrentSettings` requests persistence on the monitor after a successful write; it is normally unnecessary. `Switch-To-This-PC.cmd` and `Switch-To-Other-PC.cmd` remain aliases for the shorter wrappers.

## Configuration, upgrades, and removal

Default locations:

- Application: `%LOCALAPPDATA%\Monitor Tools\app`
- Configuration: `%LOCALAPPDATA%\Monitor Tools\data\monitor-profiles.json`
- Operation logs: `%LOCALAPPDATA%\Monitor Tools\logs`

`config-path.txt` in the application directory resolves the active configuration. Source checkouts use the JSON file beside the scripts. Installation migrates existing configuration with backups, and stages application updates with rollback on deployment failure. Keep configuration backups until the upgraded app works on your desk.

Install the complete setup package when upgrading to the worker version. The installed executables are `app\MonitorTools.exe` and `app\MonitorTools.Worker.exe` beneath the application root above. A source-code push or local build does not update an installed copy. If profiles change after the setup window read them, including an edit saved from the tray while setup is open, installation stops rather than overwriting the newer edit; reopen setup to load those settings.

Upgrades keep what they cannot see or were not asked to change. Saved `this-pc`/`other-pc` settings for a monitor that is asleep or disconnected during setup are carried forward, and setup reports how many; the install-time preview warns that those monitors were not previewed. This applies to monitors saved by physical ID, not to legacy position keys. If the saved profile file exists but cannot be read, setup stops until you choose Refresh rather than starting from scratch. Existing hotkeys are kept unless you decline them, including when you enter new profiles interactively; the default `Ctrl+Alt+1`/`Ctrl+Alt+2` pair is added only when no hotkeys exist, and Repair never changes hotkeys. An unattended script upgrade that keeps existing profiles also keeps the sign-in startup setting. Files that an earlier version installed and the new one no longer ships are removed.

If an install fails, the previous application is restored and the tray is started again if it had been running. A script install or Repair also restarts a tray that was running, except when setup runs elevated: start Monitor Tools from the Start Menu in that case so the tray is not elevated. An install interrupted between its two directory moves is recovered from its rollback copy on the next run. Leftover rollback copies are removed only once the installation passes verification against its manifest, and uninstall removes any that belong to it.

Use **Monitor Tools** in Windows Installed Apps to repair or uninstall. Configuration is preserved by default. Each save keeps a timestamped backup beside the configuration file; only the newest 20 are retained. `Uninstall.ps1 -RemoveConfiguration` removes the configuration, those backups, migration copies, and interrupted-save temporary files, and the data directory when nothing else remains. For manual deployment, `Setup.cmd` remains available. Custom installation directories receive a separate sibling data directory.

The standalone `Install-ProfileHotkeys.ps1` still supports legacy shortcut hotkeys. Avoid registering the same keys in both shortcuts and the tray app. Remove those shortcuts with `Install-ProfileHotkeys.ps1 -Uninstall` before using tray hotkeys.

During upgrades, setup clears the old shortcut bindings and notifies Windows before the tray takes ownership. The tray retries temporary registration conflicts before warning. If a conflict persists, close the app that owns those keys or change them in **Profiles and hotkeys**, then save to retry registration. A hotkey conflict does not erase input choices or completed calibration.

See [configuration reference](docs/CONFIGURATION.md) for schema 2, partial profiles, brightness/volume scenes, and diagnostic privacy. Scene controls must be supported by the monitor; HDR or monitor-specific modes can affect their behavior.

## Troubleshooting

| Symptom | Next step |
| --- | --- |
| Command accepted but picture unchanged | Test one monitor visibly; check the port and hardware-specific mapping. |
| Cannot return to this computer | Restore the input physically, then verify the return input and inactive-link DDC/CI support. |
| Missing or ambiguous monitor | Refresh discovery and review its binding in setup after identifying it. |
| Only some monitors changed | Inspect per-monitor results and retry the selected monitor once its cause is corrected. |
| Shortcut does nothing | Keep the tray app running, check shortcut conflicts, and verify which computer receives the keyboard. |
| Unsupported brightness or volume | Omit that scene setting; input switching can still be used independently. |
| Worker stopped or operation timed out | Check which inputs are showing before requesting another switch. Unanswered switches are not automatically replayed; pending switches are canceled. The worker is recreated for a subsequent request. |

Export a read-only report from the tray or command line:

```powershell
.\Export-Diagnostics.ps1 -OutputPath "$env:USERPROFILE\Desktop\monitor-diagnostics.json"
```

Device identifiers are redacted by default. `-IncludeCapabilities` and `-IncludeIdentifiers` explicitly include deeper hardware information. Review reports before sharing. Recent operation records retain the newest 100 files for at most 30 days under `%LOCALAPPDATA%\Monitor Tools\logs`. The launcher writes its most recent failure to `%LOCALAPPDATA%\Monitor Tools\logs\last-error.log` (honoring `MONITOR_TOOLS_LOG_DIRECTORY`), so check its timestamp. Unexpected tray errors are appended to `tray-error.log` in the same logs directory.

## Build, test, and release

No package downloads are required by the build script. It uses the installed .NET Framework compiler:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Build-Setup.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-AllTests.ps1 -IncludeExecutable
pwsh -NoProfile -File .\tests\Run-AllTests.ps1
```

The build produces `dist\Setup.exe`, `dist\MonitorTools.exe`, and `dist\MonitorTools.Worker.exe`. Use the installer to deploy the complete application. The installer payload contains only files tracked by git (runtime scripts, executables, `docs/`, and `examples/`; not `tests/` or contributor files), so run `git add` on a new file before building if it should ship. Building outside a git checkout requires `-AllowUntrackedFiles`. Tests use mock monitor calls and isolated installation files, never real input changes. Worker tests cover input/scene validation, queue priority, crash recovery, configuration backups, privacy, and process lifetime. Topology tests verify native structure layouts in both x86 and x64. `Setup.exe --verify-package` checks extraction without discovery; `Setup.exe --render-preview <absolute-png-path>` renders sample setup UI.

See [worker architecture](docs/WORKER-ARCHITECTURE.md) for the control protocol, backend boundary, and performance measurement limits. The PowerShell command-line and setup calibration paths remain supported.

For development continuity, start with the [session handoff](docs/SESSION-HANDOFF.md), [changelog](docs/CHANGELOG.md), and [worker decision record](docs/decisions/0001-persistent-csharp-worker.md). The handoff distinguishes local test passes, hosted CI results, installed state, and pending physical verification.

**Visual integration tests run automatically in CI** and with `-IncludeExecutable`. Nine screenshot baselines cover setup states, scrolling, compact windows, and editing/saving a profile. They check real compiled WinForms controls with synthetic data, without switching your monitors. Run just these tests with `powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Visual.ps1` after building. Open `build/visual-tests/index.html` for results; CI retains screenshots and highlighted differences on failure. The baselines assume ClearType font smoothing. When your Windows account uses a different setting, a local run still checks layout but skips the pixel comparison and says so. CI and `-RequirePixelComparison` always run the comparison and, if it fails, lead with the font-smoothing difference. See [visual test instructions](tests/visual/README.md) for coverage, rendering limits, and deliberate baseline updates.

Maintenance scripts live in `tools/`: `Check-Documentation.ps1` (Markdown links, code fences, JSON examples), `Measure-Performance.ps1` and `Measure-WorkerReadOnly.ps1` (benchmarks; the second reads the real monitor inventory but never writes), and `Test-HotkeyAvailability.ps1` (whether the default hotkeys are free).

`VERSION` controls release versioning, including the setup manifest. GitHub Actions tests Windows PowerShell 5.1, PowerShell 7, and the compiled executables. A matching `v<VERSION>` tag publishes the installer and its SHA-256 checksum. Signing uses `SIGNING_PFX_BASE64` and `SIGNING_PFX_PASSWORD` workflow secrets; without a certificate the installer is unsigned. Local signing uses `Build-Setup.ps1 -SigningCertificateThumbprint <thumbprint>`.

See [AGENTS.md](AGENTS.md) for contributor guidelines, [TESTING-NOTES.md](TESTING-NOTES.md) for physical outcomes, [hardware notes](docs/HARDWARE-NOTES.md) for the original investigation, and [PowerToys assessment](docs/POWERTOYS-INTEGRATION.md) for optional integration considerations. Licensed under the GNU General Public License v3.0 ([LICENSE](LICENSE)).
