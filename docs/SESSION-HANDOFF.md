# Session handoff

Recorded September 21, 2026. This captures the September 15–17 implementation and hardware investigation, plus the subsequent documentation review. Hardware observations are dated evidence, not a fresh inspection of the installed application.

## Repository state and milestones

The implementation was committed and pushed to `main`:

| Commit | Outcome |
| --- | --- |
| `d2de23c` | Windows setup executable and corrected Samsung input mappings. |
| `10804e0` | Guided calibration, tray profiles/hotkeys, scenes, installation lifecycle, diagnostics, and automatic visual tests. |
| `809465a` | Legacy shortcut hotkey handoff and bounded registration retries. |
| `14cbfe3` | Persistent C# worker, asynchronous tray commands, queue/recovery tests, GPU topology, and upgrade safeguards. |

`VERSION` remains `2.0.0`; the worker work did not create a release tag or publish a signed installer. Build artifacts are ignored by Git. A pushed source commit does not upgrade an installed copy.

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
