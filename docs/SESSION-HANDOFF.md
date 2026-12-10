# Session handoff

Recorded September 21, 2026 and updated December 10, 2026. This captures the September 15–17 implementation and hardware investigation, the subsequent documentation review, the November 30 code review and fixes, the December 9 identity fix, and the December 10 `2.1.1` remediation wave. Hardware observations are dated evidence, not a fresh inspection of the installed application.

## December 10, 2026 remediation wave (`2.1.1`)

Waves 0–2 implemented the full December 10 review remediation (`H1`–`H4`, `M5`–`M12`, `L1`–`L7`, `A1`, `D1`, `R1`) across both engines, the worker client, the WinForms tray and setup UI, installation/repair/diagnostic scripts, build manifests, and documentation. See the [changelog](CHANGELOG.md) for the item-by-item summary.

- **Packaging and repository updates:** `VERSION` was bumped from `2.1.0` to `2.1.1` (no tag created), embedded Windows 10/11 manifests were added for Setup, the tray (`dpiAware`), and the worker, `Build-Setup.ps1` now enforces git-tracked source checks before compiling, `tools/Check-Documentation.ps1` runs in CI, and a root `GPL-3.0` [LICENSE](../LICENSE) was added (resolving open item #4 below).
- **Deferred follow-up:** Optional consolidation into a shared `app\MonitorTools.Engine.dll` (`A1`) remains deferred; cross-engine parity tests cover both engines instead.
- **Safety boundaries:** All remediation work used mock hardware and isolated temporary directories. No real monitor writes (`SetVCPFeature`) occurred, and the live `%LOCALAPPDATA%\Monitor Tools` installation was not modified or restarted.
- **Wave 3 validation (December 10, 2026):** `Build-Setup.ps1` built version `2.1.1` (`dist\Setup.exe` `2.1.1.0`, `MonitorTools.exe`, and `MonitorTools.Worker.exe` with embedded manifests). All validation gates passed on `HEAD` `1a18e4b`: `Run-AllTests.ps1 -IncludeExecutable` passed on Windows PowerShell `5.1.26100.9818` (`All suites passed.`), `pwsh Run-AllTests.ps1` passed on PowerShell `7.6.10` (`All suites passed.`), and `tools\Check-Documentation.ps1` passed (`12 Markdown files, 36 relative links/anchors, code fences, and 1 JSON example(s)`). Visual verification performed and passed `9/9` pixel comparisons (`changedPixels = 0`, `ClearType` matched baseline). Physical desk installation and live verification of `2.1.1` remain pending user execution in Wave 4.

## December 9, 2026 changed monitor IDs

A tray hotkey failed with `Monitor target 'id-a600674df9a084734af5' was not found`. The installed build is `2.1.0`, installed November 30 according to `install-manifest.json`. Read-only listing showed that the left and right G60SD monitors now report EDID product codes `75D2` and `75C9` instead of the saved `75C2`, with unchanged serials (`HNAY501078`, `HNAY702407`). The stable ID hashes manufacturer, product code, and serial, so both IDs changed. The center monitor (`75CB`) kept its ID. The left monitor also moved from adapter instance `25eeb2d0` to `1cf8e02`, which suggests a cable or port change; the cause of the product-code change was not established.

- The installed configuration was remapped to the new IDs (`id-c99d0957eceeb5072dee` left, `id-9be5868e441b38983759` right) through `Save-MonitorToolsConfig`, which kept a timestamped backup. A `-WhatIf` preview of `other-pc` resolved all three monitors. No input was switched.
- Both engines now fall back to the saved `monitors` entry when a profile's ID is not connected: a live monitor with the same EDID serial (and model, when saved) is used if exactly one matches and its current ID is not already bound to a saved entry. Two live matches fail as ambiguous. Connection-fallback identities never use this path. Stable ID material is unchanged.
- The fix is built and tested but **not installed**. Setup does not use the serial fallback; it looks up a monitor's saved inputs by its live ID or position.

## November 30, 2026 review and fixes

A full review found the hardware-safety core sound (complete-plan validation before writes, no automatic replay) and fixed the defects below. No monitor input was switched, nothing was installed, and the running tray was not stopped. See the [changelog](CHANGELOG.md) for the complete list.

**Both hosted CI failures are explained.**

- `TestProductionTransport` / `Invalid JSON primitive` (run 35298367790): reproduced locally by launching `tests\Test-WorkerClient.ps1` under `chcp 65001`; it passed under 437. With a UTF-8 parent console, .NET Framework's `Process.Start` writes a byte-order mark into the worker's redirected input before the first request, and neither the worker nor the test stub skipped it. `tests\Test-WorkerService.ps1` failed the same way against the real worker, so this was a product defect, not only a test artifact: a tray on a system whose ANSI code page is 65001 would never have reached its worker. Fixed in `engine/Worker.cs`; both suites now also run under 65001.
- `Test-Engine.ps1` "expected '3', received '1'" ([run 35675839016](https://github.com/ekalb81/monitor-tools/actions/runs/35675839016), the documentation commit): the test chose the "latest" operation log by file name. Names carry a timestamp and a random GUID, and Windows PowerShell 5.1's clock advances in steps (0.5–1 ms measured on Twingo), so two logs written within one step sort by GUID. This cause is inferred from the code and the received value, not reproduced. The test now reads the file its own operation created. `MonitorTools.Common.ps1`, `Export-Diagnostics.ps1`, and `engine/WorkerDiagnostics.cs` still order records by name for retention and "latest 20"; a tie there can only misorder records written within the same clock step.

**Local validation on November 30** used Windows PowerShell **5.1.26100.9818** and PowerShell **7.6.10**. `Build-Setup.ps1` succeeded, `Run-AllTests.ps1 -IncludeExecutable` passed on 5.1, and `Run-AllTests.ps1` passed on 7. The two worker suites also passed when launched under code page 65001. **The pixel comparison of the nine visual fixtures was skipped**, because font smoothing is turned off for this Windows account (`HKCU\Control Panel\Desktop\FontSmoothing = 0`) while the baselines were captured with ClearType; layout assertions ran and passed. The setup window and profile editor code changed, and the evidence that their rendering did not is indirect: a forced comparison (`-RequirePixelComparison`) reported the same changed-pixel ratio for every fixture before and after the changes, to eight decimal places, so the only differences from the baselines remain the text antialiasing. That is not a passing pixel comparison.

**Hosted CI is green.** The fixes were committed as `c9c779e` and pushed to `main` on November 30. Before the push, a fresh clone of that commit (LF line endings, tracked files only) built and passed both suites locally. [Run 46506935040](https://github.com/ekalb81/monitor-tools/actions/runs/46506935040) then passed every step on the hosted runner with the `@v7` actions: build, the Windows PowerShell and executable suites, and the PowerShell 7 suites. Its visual suite compared all nine fixtures against their baselines and passed, which is the pixel verification the local run could not give. This is the first passing hosted run since the worker commit.

**Review of the fixes.** Two independent reviews of the first round found further defects, all fixed and tested before this record was written. The most serious: carrying forward an undetected monitor made the install-time profile preview fail, so setup could not install while a saved monitor was asleep. Others included setup and the installer choosing different profile files, a failed rollback followed by deletion of the preserved copy, and an editor rule that blocked saving any configuration containing an empty profile.

**Not exercised.** The tray's new dialog guards, exception handling, and balloon were compile-checked and unit-tested where headless tests could reach them; the real tray was not launched. Installer changes were tested against isolated temporary roots with stand-in executables, never against the real installation.

**Installed state on Twingo, inspected November 30.** The installed copy is still the September 18 build from before the worker: `app\MonitorTools.exe` is present and `app\MonitorTools.Worker.exe` is not. Its manifest reports `2.0.0`. `VERSION` was bumped to `2.1.0` after this inspection, so an installed copy that reports `2.1.0` is a build of the current sources. It is in daily use; operation logs run through late November. *(Historical note: this pre-upgrade `2.0.0` snapshot is superseded by the later November 30 `2.1.0` installation documented in the December 9 section above.)*

**Open items.**

1. Install the current build (`2.1.0`) through `dist\Setup.exe`, and confirm the tray has its worker. This will be the first run of the revised installer against a real installation.
2. Verify switching and return with the compiled tray path on the desk and record the visible result in `TESTING-NOTES.md`.
3. Test a brightness/volume scene on the desk. Scene write order (input first) was deliberately left unchanged; see the [configuration reference](CONFIGURATION.md).
4. Choose a license; the repository is public and has none.

The sections below are the September record. Where they say the CI root cause is unknown or name only one failure, this section supersedes them.

## Repository state and milestones

The implementation was committed and pushed to `main`:

| Commit | Outcome |
| --- | --- |
| `d2de23c` | Windows setup executable and corrected Samsung input mappings. |
| `10804e0` | Guided calibration, tray profiles/hotkeys, scenes, installation lifecycle, diagnostics, and automatic visual tests. |
| `809465a` | Legacy shortcut hotkey handoff and bounded registration retries. |
| `14cbfe3` | Persistent C# worker, asynchronous tray commands, queue/recovery tests, GPU topology, and upgrade safeguards. |
| `c9c779e` | November 30 review fixes: worker byte-order mark, setup and installer safeguards, editor validation, backup retention, test and CI repairs. |
| `0d7d362` | Recorded passing hosted CI (`run 46506935040`) for the November 30 review fixes. |
| `ed35547` | Preserved the observation explaining why hotkeys moved away from shortcuts. |
| `ad5b6b3` | Bumped `VERSION` to `2.1.0` without creating a tag. |
| `d012555` | December 9 identity fix: resolved changed monitor IDs by saved EDID serial across both engines. |

`VERSION` was bumped to `2.1.0` on November 30 (`ad5b6b3`) and to `2.1.1` in the December 10 remediation wave without creating a release tag or publishing a signed installer. Build artifacts are ignored by Git. A pushed source commit does not upgrade an installed copy.

## What happened on Twingo

The initial installer choices used standard HDMI 1 (`0x11`). Only the side monitors switched away, and they would not return through that mapping. The user manually restored them. Subsequent timed, individual tests established the desk's actual HDMI code, `0x05`, and the user confirmed each screen switched away and returned. A full-profile round trip through the PowerShell launcher was also visibly confirmed.

| Monitor | Twingo / `this-pc` | Other computer / `other-pc` | GPU observed September 17 |
| --- | --- | --- | --- |
| Left | `0x05` | DisplayPort 1 (`0x0F`) | AMD Radeon graphics |
| Center | DisplayPort 1 (`0x0F`) | `0x05` | NVIDIA GeForce RTX 3080 |
| Right | `0x05` | DisplayPort 1 (`0x0F`) | NVIDIA GeForce RTX 3080 |

All three were identified as Samsung Odyssey G60SD. The AMD motherboard does not determine which GPU drives each screen. Windows `DISPLAY` numbers changed between observations; stable EDID IDs and explicit bindings matter. These input values apply to this tested wiring, not every Samsung panel.

During the later tray upgrade, setup reported both default hotkeys unavailable. Saved mappings and individual calibration records were intact. Inspection found one tray process and no remaining legacy hotkey shortcuts. A registration probe found both keys free; restarting the installed tray then made them unavailable to the probe, consistent with successful tray registration. No monitor switch was triggered during that diagnosis. The code fix clears shortcut bindings before deleting them and retries temporary error 1409 up to ten total attempts.

The last inspected schema-2 setup had individual tests verified, but `profileCalibration` was untested. Earlier full-desk confirmation is separate historical evidence; do not silently mark a new calibration record verified.

## Architecture and implementation decisions

The performance review found blocking UI saves/diagnostics, overlapping scans, fresh PowerShell startup and interop compilation per command, and current-input reads that the tray did not use. The selected solution keeps WinForms and moves the tray control path to a persistent, per-user C# child process. See the [decision record](decisions/0001-persistent-csharp-worker.md) and [runtime architecture](WORKER-ARCHITECTURE.md).

The worker uses private inherited pipes, serializes requests, prioritizes queued profiles, combines rescans, and preserves partial results. An unanswered switch is never automatically replayed. Windows DDC/CI remains the only control backend; NVIDIA/AMD-specific backends and a language rewrite were considered but not implemented. Topology APIs add GPU metadata without changing legacy identity material. Fresh handles and identity reads are retained instead of adding a cross-operation cache.

Final review also fixed a concurrent profile-save/installation race, process-exit races during upgrades, and case-insensitive diagnostic redaction. The script engine and setup return tests remain supported, so future behavior changes need parity tests across both engines.

## Validation and measured limits

Local implementation validation passed on Windows PowerShell **5.1.26100.9444** and PowerShell **7.6.5**. The complete executable suite passed, including all nine visual fixtures. Focused reruns covered the final lifecycle, configuration, privacy, client, and engine changes; the final installer passed package verification. Automated switching tests used mocks.

Read-only hardware discovery returned the same three stable IDs in both engines. Warm worker inventory had a **2.78 ms median**, ping **0.34 ms**, and first ping including startup **100.88 ms**. These are discovery/transport measurements, not visible switching latency. Earlier fresh-process benchmarks measured approximately **366 ms** with runtime interop compilation versus **204 ms** loading precompiled helpers; those synthetic scenarios are not directly comparable to the hardware inventory measurement. See [testing notes](../TESTING-NOTES.md) for methodology and physical evidence.

**Hosted CI is not green for the worker commit.** Checked September 21: [run 35298367790](https://github.com/ekalb81/monitor-tools/actions/runs/35298367790) for `14cbfe3` built successfully, then failed in `Test-WorkerClient.ps1` / `WorkerClientTests.TestProductionTransport` with an unexpected worker exit and `Invalid JSON primitive`. Later executable suites, visual tests, and the PowerShell 7 step were not reached. No visual report was produced in that run. The root cause is not established; inspect the redirected test-worker JSON/encoding path before changing production behavior. The preceding [hotkey commit run](https://github.com/ekalb81/monitor-tools/actions/runs/35291885877) and [guided setup run](https://github.com/ekalb81/monitor-tools/actions/runs/35278064407) passed.

## Installation state and next steps

At the end of worker implementation, the new code was built but **not installed on Twingo**. This documentation review did not reinstall or switch monitors. No later user confirmation establishes that the compiled switching path has been physically tested.

1. Investigate the hosted worker-client failure and obtain a passing CI run.
2. Build current sources with `powershell -NoProfile -ExecutionPolicy Bypass -File .\Build-Setup.ps1` and rerun the suites documented in the [README](../README.md#build-test-and-release).
3. Upgrade through the complete `dist/Setup.exe` package; preserve saved mappings and calibration metadata. Confirm the running tray has its worker available.
4. Intentionally verify switching and return with the compiled tray path, then record the user's visible observations. Setup calibration still exercises the PowerShell engine.

Default application root is `%LOCALAPPDATA%\Monitor Tools\app`; executable paths are beneath its `app\` subdirectory. Configuration is `%LOCALAPPDATA%\Monitor Tools\data\monitor-profiles.json`; logs are `%LOCALAPPDATA%\Monitor Tools\logs`. Read `config-path.txt` at the application root when inspecting a custom installation.

Local-only evidence includes `build/worker-performance/results.json`, `build/performance-review/results.json`, and `build/visual-tests/index.html`. These are ignored, can be overwritten, and will not exist in a fresh clone. The durable conclusions are recorded here and in `TESTING-NOTES.md`; do not treat an old `dist/Setup.exe` or an ignored report as evidence for newer source changes.

The September 21 documentation review checked all 11 Markdown files, 27 relative links/anchors, balanced code fences, and the JSON configuration example. Runtime tests were not rerun for this documentation-only change. The new documents live under `docs/` so future setup builds include them through the existing recursive documentation packaging.
