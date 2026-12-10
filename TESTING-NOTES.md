# Testing Notes

This file captures the important observed behaviors from interactive testing so they are not lost.

## Review remediation checks (December 10, 2026 — 2.1.1)

No physical monitor switching (`SetVCPFeature`) was performed and nothing was installed; all results below come from software-only validation with mock hardware and isolated temporary directories (`%LOCALAPPDATA%\Monitor Tools` remained untouched). See the [session handoff](docs/SESSION-HANDOFF.md) for the remediation summary.

- **Build (`2.1.1`):** `Build-Setup.ps1` compiled `dist\Setup.exe` (`2.1.1.0`), `MonitorTools.exe`, and `MonitorTools.Worker.exe` with embedded Windows 10/11 manifests.
- **Test suites (Windows PowerShell `5.1.26100.9818` and PowerShell `7.6.10`):**
  - `Run-AllTests.ps1 -IncludeExecutable` passed on Windows PowerShell `5.1.26100.9818` (`All suites passed.`).
  - `Run-AllTests.ps1` passed on PowerShell `7.6.10` (`All suites passed.`).
  - Both worker suites (`Test-WorkerClient.ps1` and `Test-WorkerService.ps1`) passed under both code pages `437` and `65001` (UTF-8 parent console).
  - `tools\Check-Documentation.ps1` passed (`12 Markdown files, 36 relative links/anchors, code fences, and 1 JSON example(s)`).
- **Visual pixel comparison (`9/9`):** All 9 visual fixtures (`setup-default`, `setup-verified`, `setup-failure`, `setup-busy`, `setup-compact`, `setup-scroll`, `editor-default`, `editor-compact`, `editor-edited`) ran and passed pixel comparison (`pixelComparison.status = "compared"`, `ClearType` matched baseline, `changedPixels = 0` across all 9 fixtures, verified in `build/visual-tests/index.html`).

## Changed EDID product codes (December 9, 2026)

- Hardware: three Samsung Odyssey G60SD monitors on Twingo. `Switch-MonitorInput.ps1 -List` reported product codes `75D2` (left, serial `HNAY501078`) and `75C9` (right, serial `HNAY702407`); the saved configuration recorded `75C2` for both. Center (`75CB`, `HNAX803458`) was unchanged. The changed product codes produced new stable IDs, and the `other-pc` hotkey failed with "Monitor target ... was not found" before any write.
- After remapping the installed configuration, `Switch-MonitorInput.ps1 -Profile other-pc -ConfigPath <installed config> -WhatIf` resolved all three monitors. No physical switch was performed. The right monitor's calibration is still `untested`.
- Saved-serial fallback tests passed in both engines (`Test-Engine.ps1` on Windows PowerShell 5.1.26100.9818 and PowerShell 7.6.10; `Test-CompiledEngine.ps1`). `Build-Setup.ps1`, `Run-AllTests.ps1 -IncludeExecutable` on 5.1, and `Run-AllTests.ps1` on 7.6.10 passed.

## Review fixes (November 30, 2026)

No physical switching was performed in this session, and nothing was installed. All results below are software tests with mock hardware and isolated installation paths. The [session handoff](docs/SESSION-HANDOFF.md) has the full account.

- The hosted `TestProductionTransport` failure was reproduced on Twingo: `tests\Test-WorkerClient.ps1` and `tests\Test-WorkerService.ps1` failed when launched under `chcp 65001` and passed under `chcp 437`. Cause: a UTF-8 byte-order mark ahead of the worker's first request. After the fix both pass under both code pages.
- The second hosted failure, in `Test-Engine.ps1`, is attributed to choosing an operation log by file-name order. It was not reproduced; the test no longer depends on that order and passed 20 of 20 consecutive runs on Windows PowerShell 5.1.
- `Build-Setup.ps1`, `Run-AllTests.ps1 -IncludeExecutable` on Windows PowerShell 5.1.26100.9818, and `Run-AllTests.ps1` on PowerShell 7.6.10 passed. The visual suite ran its layout assertions and **skipped the pixel comparison**: font smoothing is off for this Windows account, and the baselines were captured with ClearType (confirmed from colored subpixel fringes in the baseline images). Before the harness change, all nine fixtures failed with text-only pixel differences and identical layout.
- Hosted CI passed for the pushed fixes (`c9c779e`, [run 46506935040](https://github.com/ekalb81/monitor-tools/actions/runs/46506935040), Windows PowerShell 5.1.20348.5773 on the runner). Its visual suite did compare all nine fixtures against the baselines and passed.
- Read-only inspection: the installed application is still the September 18 build without `MonitorTools.Worker.exe`. The compiled tray switching path and brightness/volume scenes remain untested on the desk.

## Continuity review (September 21, 2026)

The worker implementation was pushed as `14cbfe3`. See the [session handoff](docs/SESSION-HANDOFF.md) for the commit timeline, architecture decisions, installed-state boundary, and next steps.

Local passes below remain valid historical observations, but hosted validation differs: [GitHub Actions run 35298367790](https://github.com/ekalb81/monitor-tools/actions/runs/35298367790) built the worker commit successfully, then failed in `Test-WorkerClient.ps1` / `TestProductionTransport` with `Invalid JSON primitive` and an unexpected worker exit. Later executable suites, visual fixtures, and the PowerShell 7 step were not reached. Root cause has not been established. This documentation review records the failure; it does not establish a fix.

During the September 17 upgrade, the user completed individual guided return tests and setup retained those verified records. The inspected whole-profile calibration record was still untested. Earlier confirmed PowerShell full-desk switching does not validate the new compiled tray path. The worker build was not deployed by the implementation session; no subsequent installation or physical verification was confirmed in this conversation.

## Compiled worker checks (September 17, 2026)

The tray now uses a persistent C# worker for profile switching and discovery. Automated tests cover both engines, complete-plan validation, partial results, bounded retries, worker priority/coalescing, timeout and crash recovery without replay, UTF-8 process transport, configuration backups, diagnostics redaction, and x86/x64 topology structure layouts. The Windows PowerShell 5.1 executable suite, including all nine visual fixtures, passed. PowerShell 7 runs the script compatibility suites.

Read-only checks on Twingo found the same three stable monitor IDs in the compiled worker and PowerShell engine. Active topology maps the left monitor to AMD graphics, and the center/right monitors to NVIDIA graphics. No input, brightness, or volume writes were performed. Existing calibration records and the earlier visible switching observations remain the physical evidence; the compiled switching path still needs a user-observed desk test.

Local timing used the built worker over redirected pipes, with two warm-up requests followed by ten samples per action. Warm `ping` round trips had a **0.34 ms** median; lightweight inventory of the three real monitors had a **2.78 ms** median (2.50–4.13 ms). The first ping including process startup took **100.88 ms**. These measurements include the PowerShell benchmark caller's serialization and response parsing, and logging for inventory. They do not measure a visible monitor switch or imply a firmware speedup. Native handles and identity information are reacquired per operation; no cross-operation identity cache is needed for this measured inventory cost.

## Version 2 implementation checks: 2026-09-17

Read-only discovery on Twingo identified all three monitors as **Odyssey G60SD**, with distinct `edid-serial` identities for left, center, and right. No input, brightness, or volume writes were performed during this implementation session. This confirms identity discovery on the current connections; it does not establish persistence across cable changes or another graphics driver.

Automated suites use separate native mocks for monitor control and identity. They exercise named/partial profiles, scene normalization, preview behavior, partial failures, return attempts, configuration backups, diagnostics, and isolated installation files. Run `tests/Run-AllTests.ps1` on Windows PowerShell 5.1 and PowerShell 7, and add `-IncludeExecutable` on 5.1 after building for the executable/UI bridge tests.

Observed implementation validation: `Run-AllTests.ps1 -IncludeExecutable` passed on Windows PowerShell **5.1.26100.9444**; `Run-AllTests.ps1` passed on PowerShell **7.6.5**. The six headless editor/setup behavior cases passed, including duplicate friendly labels, scene/hotkey preservation, legacy targets, and calibration invalidation. Version **2.0.0** compiled successfully; embedded-package verification and sample setup rendering passed. `git diff --check` passed. The produced installer is unsigned; signing and remote release publication were not exercised.

At this implementation checkpoint, guided calibration, brightness/volume scenes, and tray hotkeys still required desk testing. The later individual setup tests are recorded above; brightness/volume scenes and the compiled tray switching path still lack user-observed verification. Earlier confirmed `0x05`/`0x0F` input results below remain the hardware evidence; software test passes are not visual switching verification.

## Upgrade hotkey handoff (September 17, 2026)

The first upgrade from shortcut hotkeys to the tray reported both `Ctrl+Alt+1` and `Ctrl+Alt+2` unavailable. The saved input choices and individual calibration records were intact. Inspection found one tray process and no remaining legacy profile shortcuts. A subsequent native registration probe could acquire and immediately release both keys; restarting the installed tray then made both unavailable to the probe (Windows error 1409), consistent with the tray successfully acquiring them. No profile was invoked or monitor input changed during this diagnosis. The timing is consistent with Explorer releasing the deleted shortcut bindings after the tray's initial attempt.

An earlier observation explains why hotkeys moved away from shortcuts. Before the Windows reinstall in early September 2026, the original `.lnk` shortcut hotkeys became unreliable even while the shortcuts still existed and pointed to the correct target. The cause was not established. A background PowerShell listener that registered the keys directly with `RegisterHotKey` replaced them at the time; the tray app later took over that role and the listener was never merged. This was recorded only in a work-in-progress snapshot dated September 3, 2026 (`8bdb561`, branch `wip/pre-reinstall-2026-09`, deleted November 30 after this note was written). Treat the legacy shortcut hotkeys that `Install-ProfileHotkeys.ps1` still installs as the less reliable option.

Legacy shortcut removal now clears and saves each binding, flushes its shell update notification, and then removes it with a deletion notification. Regression tests check this order and ensure `-WhatIf` performs none of those actions. The tray retries error 1409 up to ten total attempts, one second apart, without dropping successful registrations. Mock-only tests cover recovery, persistent/nontransient failures, configuration replacement, and disposal.

## Automated visual integration (September 17, 2026)

Nine client-area fixtures render the compiled setup and profile editor with synthetic data at 96 DPI. They cover default/verified/failed/busy setup states, compact sizes, six-monitor scrolling, and editing/saving a brightness scene. Initial layout assertions caught the editor grid covering its instructions and clipped column headings; docking order and automatic heading height were corrected. Reviewed PNG baselines and repeated local comparisons pass. Comparator self-tests also reject missing content, moved controls, dimension changes, and corrupt inputs.

These tests run with `Run-AllTests.ps1 -IncludeExecutable` and in the Windows workflow. Reports live in `build/visual-tests/`; baseline updates are explicit and disabled in CI. Local verification used Windows 11. As checked September 21, hosted runs for `10804e0` and `809465a` passed; the `14cbfe3` run failed earlier in worker-client tests and never reached visual rendering. Classic control rendering reduces theme differences but does not establish high-DPI or physical DDC/CI coverage.

## Verified Twingo setup: 2026-09-15

Host: Windows 11 personal desktop, AMD motherboard, called **Twingo**. WMI identifies all three monitors as Odyssey G60SD; the DDC inventory describes them as Generic PnP Monitor.

The standard `hdmi1` code (`0x11`) did not visibly switch the center monitor to the other computer or return the side monitors to Twingo. DisplayPort selection (`0x0F`) worked. There was no launcher error log, and all three monitors remained readable.

Each monitor was then tested separately, with an automatic return using the same acquired monitor handle. The user visually confirmed that **each monitor showed the other computer and returned to Twingo**. No `SaveCurrentSettings` call was used.

| Position | Device at this test | Twingo (`this-pc`) | Other computer (`other-pc`) |
| --- | --- | --- | --- |
| left | `\\.\DISPLAY5` | HDMI: `0x05` | DisplayPort: `0x0F` |
| center | `\\.\DISPLAY1` | DisplayPort: `0x0F` | HDMI: `0x05` |
| right | `\\.\DISPLAY2` | HDMI: `0x05` | DisplayPort: `0x0F` |

This resolves the old destination ambiguity: `0x05` selects the tested HDMI connection. Its destination depends on each monitor's wiring. The repository and installed profiles now use this verified mapping. Setup offers **HDMI (Samsung 0x05)** as an explicit option; standard HDMI aliases remain unchanged for other hardware.

After updating the installed profiles (with a backup of the old file), both complete profiles were exercised through the installed `Run-Profile.ps1` launcher, with a six-second interval and automatic return. The user confirmed that all three monitors showed the other computer and returned to Twingo. The existing hotkeys target that same launcher and reload the corrected configuration on each invocation.

The device/position mapping differs from the earlier snapshot below. Do not treat `DISPLAY` identifiers or position labels as permanent identities. These results apply to the tested wiring and monitors, not every Samsung monitor or HDMI port.

## Historical environment snapshot

- Model family reported by Windows: `G60SD_S27DG60xS`
- Windows layout during testing:
  - `left` = Windows display `2`
  - `center` = Windows display `1`
  - `right` = Windows display `3`
- Script position mapping:
  - `left` = `\\.\DISPLAY2`
  - `center` = `\\.\DISPLAY1`
  - `right` = `\\.\DISPLAY5`

## DDC/CI reachability

- The Samsung monitors enumerate through the standard Windows `Dxva2.dll` low-level monitor APIs.
- The `right` monitor remained readable from this PC even while its visible picture was on the other computer's input.
- Successful read operations on the inactive-link test path included:
  - capabilities-length query
  - capabilities-string query
  - VCP `0x60` input-source read

## Input switching observations

- Standard alias-based `hdmi1` switching did not behave reliably for the `right` monitor on the inactive-link path.
- The following command was observed to work for switching the `right` monitor from the other input back to this PC:

```powershell
.\Switch-MonitorInput.ps1 -SetMonitor @('right=0x05')
```

- `-SaveCurrentSettings` was tested and is not required for that observed working command.
- `right=hdmi1` and `right=hdmi1 -SaveCurrentSettings` did not produce the same visible result in testing.
- Immediate VCP source readback should not be treated as the source of truth after a write. The on-screen switch behavior is more trustworthy than the immediate `GetVCPFeature(0x60)` value.

## Historical profile assumption

The old test described `right=0x05` as returning to this PC, but the old `other-pc` profile assigned it to the other computer. The September 15 tests above resolve that ambiguity for Twingo's current wiring. The following values document the superseded assumptions; new users should verify their own wiring and both directions.

- `this-pc` profile:
  - `left` = `displayport1`
  - `center` = `displayport1`
  - `right` = `displayport1`
- `other-pc` profile:
  - `left` = `hdmi1`
  - `center` = `hdmi1`
  - `right` = `0x05`

## Script notes

- The script was optimized so the fast switch paths do not fetch the full capabilities string before sending a source-switch command.
- The embedded native type was updated to avoid `Add-Type` collisions when rerunning the script in the same PowerShell session.
