# Visual integration tests

Run from the repository root on Windows:

```powershell
.\Build-Setup.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Visual.ps1
# Also included in the complete Windows PowerShell suite:
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-AllTests.ps1 -IncludeExecutable
# Always run the pixel comparison, even if this session's font smoothing differs from the baseline (CI always does):
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Visual.ps1 -RequirePixelComparison
```

No additional packages are required. The runner compiles its helpers with the Windows .NET Framework compiler, loads the actual `dist/Setup.exe` and `dist/MonitorTools.exe` UI classes, and uses synthetic configuration. Build first so the tests exercise your current code.

## Coverage

Nine checked-in client-area screenshots cover:

- Setup: default, individually verified, failed return, busy, minimum window size, and six-monitor scrolling.
- Profile editor: default, minimum window size, and an edited brightness scene.

The renderer also checks layout overlap, clipped controls and headings, verification-dependent buttons, busy-state locking, scroll behavior, and saving an edited brightness value without losing volume. The edit uses the real grid editor and Save button. Setup return states are supplied as fixtures; no calibration buttons are clicked. No tray host, monitor discovery, DDC/CI, installation, or global hotkey registration runs.

`DrawToBitmap` captures real WinForms controls offscreen. These tests cover rendering and selected UI interactions; they do not replace physical monitor tests or desktop automation of the complete installation flow.

## Automatic runs and reports

GitHub Actions runs the suite on pull requests, pushes to `main`, version tags, and manual workflow dispatch. The runner is pinned to `windows-2022` rather than the moving `windows-latest` alias. Each renderer process has a 60-second timeout; comparisons have 30 seconds.

Open `build/visual-tests/index.html` for expected, actual, and highlighted differences. JSON results and control bounds accompany the PNGs. CI uploads the directory as `visual-test-results` even on failure, with 14-day retention. The release job uploads a separate report. Each run clears this generated directory to prevent stale results.

An earlier failing suite can prevent visual rendering from starting; in that case the upload step has no report to retain. Check the failed step before treating an absent report as a screenshot failure. Worker queue/transport tests run separately from these UI fixtures. Dated run outcomes are recorded in [testing notes](../../TESTING-NOTES.md) and the [session handoff](../../docs/SESSION-HANDOFF.md).

## Reviewing intentional changes

```powershell
.\Build-Setup.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Visual.ps1 -UpdateBaselines
```

Review every changed PNG and the HTML report, then commit the intended images in `baselines/classic-96dpi/` with the UI change. Updates are rejected in CI, when layout/interaction assertions fail, and when the session's font smoothing does not match the baseline profile (see below). Missing images or an unexpected fixture inventory fail the normal test run; baselines are never silently created.

## Rendering profile and tolerances

Snapshots use English text, Segoe UI, classic native controls, logical 96 DPI, no OS window border, and ClearType font smoothing. High contrast is rejected. The harness changes no desktop settings. OS/runtime and font-smoothing settings are recorded in `actual/fixtures.json` for diagnosis. Windows image/font updates can still cause differences: inspect the report before accepting a new baseline. Native Windows themes and higher-DPI rendering are outside this baseline profile.

### Font smoothing

Text pixels depend on the account's font-smoothing setting, so the baseline profile records it. The baselines were captured with ClearType: their text edges carry colored red/blue subpixel fringes. `baselines/classic-96dpi/manifest.json` stores this as `fontSmoothing: true` and `fontSmoothingType: 2` (1 is standard smoothing, 2 is ClearType; the type is ignored when smoothing is off). The renderer reports the session's values (`SystemInformation.IsFontSmoothingEnabled` and `FontSmoothingType`), and `Test-Visual.ps1` compares them with the manifest and records the result in `report.json` as `pixelComparison.fontSmoothingMatchesBaseline`. The reported state is evidence, not the verdict: in required mode the pixels decide.

When they match, behavior is unchanged: the comparison runs and `pixelComparison.status` is `compared`. When they differ, every layout and interaction assertion and the image-comparer self-tests still run, and the outcome depends on the mode:

- **Required mode** (CI, or `-RequirePixelComparison`) never skips and never fails on the reported difference alone. `GITHUB_ACTIONS` or `CI` counts only when its value is `true` or `1` (case-insensitive), so `CI=false` is not CI. The pixel comparison always runs. If every fixture passes, the suite passes; the difference is recorded in `report.json` (`pixelComparison.note`) and `index.html`, and one `INFO` line says the pixels matched despite it. If a comparison fails and the reported state differs, the failure output leads with a font-smoothing explanation (expected versus actual, and how to fix it) followed by the per-fixture results. If a comparison fails while the settings match, only the per-fixture results appear.
- **Local default mode** skips only the screenshot comparison. The script prints a warning saying so, `report.json` records `pixelComparison.status` as `skipped` with the reason, `index.html` shows a banner and omits the difference images, and the final line reads `PASS (PIXEL COMPARISON SKIPPED)`. The exit code is success only if every non-pixel assertion passed. A skipped run is not pixel-verified: do not treat it as proof that the UI looks unchanged.

`-UpdateBaselines` refuses to run on a session that does not match the baseline profile, so it cannot write images with the wrong smoothing. The harness never changes the setting; to compare pixels, switch the account to the baseline profile yourself (for example through Windows' ClearType text settings) and rerun.

The comparer permits a per-channel difference of 20 and a symmetric one-pixel neighbor match for text antialiasing. At most 0.1% of pixels may differ overall, and no 32×32 tile may exceed 5%, so small missing labels cannot hide in a large window. Changed dimensions always fail. Magenta pixels mark differences. Self-tests verify tolerated changes, removed content, moved controls, dimension mismatches, and corrupt images on every run, including runs whose pixel comparison is skipped.
