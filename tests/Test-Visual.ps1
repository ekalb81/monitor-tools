[CmdletBinding()]
param([switch]$UpdateBaselines, [switch]$RequirePixelComparison)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# Only an explicit true/1 counts, so CI=false or an empty value is not CI.
function Test-EnvironmentFlag {
    param([string]$Name)
    $value = [Environment]::GetEnvironmentVariable($Name)
    return ($null -ne $value -and $value.Trim() -match '^(?i:true|1)$')
}
$inCi = [bool]((Test-EnvironmentFlag 'GITHUB_ACTIONS') -or (Test-EnvironmentFlag 'CI'))
if ($UpdateBaselines -and $inCi) { throw 'Baseline updates are disabled in CI. Review and commit them locally.' }
$root = Split-Path -Parent $PSScriptRoot
$sources = Join-Path $PSScriptRoot 'visual'
$baselines = Join-Path $sources 'baselines\classic-96dpi'
$output = [IO.Path]::GetFullPath((Join-Path $root 'build\visual-tests'))
$buildRoot = [IO.Path]::GetFullPath((Join-Path $root 'build')).TrimEnd('\') + '\'
if (-not $output.StartsWith($buildRoot, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $output) -ne 'visual-tests') { throw 'Unexpected visual artifact directory.' }
if (Test-Path -LiteralPath $output) { Remove-Item -LiteralPath $output -Recurse -Force }
foreach ($folder in @('', 'actual', 'expected', 'diff', 'tools')) { [void][IO.Directory]::CreateDirectory((Join-Path $output $folder)) }
$names = @('setup-default', 'setup-verified', 'setup-failure', 'setup-busy', 'setup-compact', 'setup-scroll', 'editor-default', 'editor-compact', 'editor-edited')
$failures = New-Object 'Collections.Generic.List[string]'
$comparisons = New-Object 'Collections.Generic.List[object]'
$renderReport = $null
# In CI and with -RequirePixelComparison the pixel comparison always runs and decides the result: the
# reported font-smoothing state is recorded and explains a failure, but never skips or pre-fails the run.
# Otherwise a session whose font smoothing differs from the baseline profile still runs every
# layout/interaction assertion and skips only the pixel comparison, saying so loudly in the console,
# report.json, and index.html.
$pixelRequired = [bool]($RequirePixelComparison -or $inCi)
$pixelComparison = [ordered]@{ status = 'not-run'; required = $pixelRequired; fontSmoothingMatchesBaseline = $null; reason = $null; note = $null; baselineFontSmoothing = $null; sessionFontSmoothing = $null }
# Profile written to a new manifest when none exists yet. An existing manifest is authoritative.
$defaultSmoothing = [pscustomobject]@{ fontSmoothing = $true; fontSmoothingType = 2 }

function Get-FontSmoothingName {
    param($State)
    if (-not [bool]$State.fontSmoothing) { return 'off' }
    switch ([int]$State.fontSmoothingType) {
        1 { return 'standard' }
        2 { return 'ClearType' }
        default { return "unknown type $($State.fontSmoothingType)" }
    }
}

function Test-FontSmoothingMatch {
    param($Expected, $Actual)
    if ([bool]$Expected.fontSmoothing -ne [bool]$Actual.fontSmoothing) { return $false }
    # The smoothing type is only meaningful while smoothing is enabled.
    if (-not [bool]$Expected.fontSmoothing) { return $true }
    return ([int]$Expected.fontSmoothingType -eq [int]$Actual.fontSmoothingType)
}

function Invoke-BoundedProcess {
    param([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds = 60)
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    # These are filesystem paths or fixed switches, never shell commands.
    if (@($Arguments | Where-Object { $_.Contains('"') }).Count) { throw 'Unexpected quote in process argument.' }
    $start.Arguments = ($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { $process.Kill(); throw "$([IO.Path]::GetFileName($FilePath)) exceeded ${TimeoutSeconds}s." }
        $stdout.Wait(); $stderr.Wait()
        if ($stdout.Result) { Write-Host $stdout.Result.TrimEnd() }
        if ($stderr.Result) { Write-Host $stderr.Result.TrimEnd() }
        return $process.ExitCode
    }
    finally { $process.Dispose() }
}

try {
    $setup = Join-Path $root 'dist\Setup.exe'
    $tray = Join-Path $root 'dist\MonitorTools.exe'
    foreach ($binary in @($setup, $tray)) {
        if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) { throw 'Run .\Build-Setup.ps1 before visual tests.' }
    }
    $compiler = @(
        (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
        (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $compiler) { throw 'The .NET Framework C# compiler is required.' }
    $renderer = Join-Path $output 'tools\RenderFixtures.exe'
    $comparer = Join-Path $output 'tools\ImageComparer.exe'
    & $compiler /nologo /target:exe /optimize+ "/out:$renderer" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll (Join-Path $sources 'RenderFixtures.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Visual renderer compilation failed.' }
    & $compiler /nologo /target:exe /optimize+ "/out:$comparer" /reference:System.Drawing.dll (Join-Path $sources 'ImageComparer.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Image comparer compilation failed.' }

    # The comparer self-tests run in every mode, including when the pixel comparison is skipped.
    $hostExecutable = (Get-Process -Id $PID).Path
    $selfTestExit = Invoke-BoundedProcess $hostExecutable @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $sources 'Test-ImageComparer.ps1'))
    if ($selfTestExit -ne 0) { throw 'Image comparer self-tests failed.' }
    $renderExit = Invoke-BoundedProcess $renderer @($setup, $tray, (Join-Path $output 'actual'))
    $renderReport = Get-Content -LiteralPath (Join-Path $output 'actual\fixtures.json') -Raw | ConvertFrom-Json
    if ($renderReport.renderProfile -cne 'classic-96dpi') { throw 'Unexpected renderer profile.' }
    $renderNames = @($renderReport.fixtures | ForEach-Object { $_.name })
    if (($renderNames -join '|') -cne ($names -join '|')) { throw 'Renderer fixture inventory changed. Update the test inventory explicitly.' }
    foreach ($fixture in $renderReport.fixtures) {
        if (-not $fixture.passed) { $failures.Add("$($fixture.name): $($fixture.errors -join ' | ')") }
    }
    if ($renderExit -ne 0 -and $failures.Count -eq 0) { $failures.Add("Renderer failed with exit code $renderExit.") }

    $manifestPath = Join-Path $baselines 'manifest.json'
    $manifestExists = Test-Path -LiteralPath $manifestPath
    $manifest = $null
    $baselineSmoothing = $defaultSmoothing
    if ($manifestExists) {
        # ReadAllText detects a UTF-8 BOM; Get-Content -Raw does not on Windows PowerShell 5.1 for BOM-less files.
        $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        $recordsSmoothing = [bool]($manifest.PSObject.Properties['fontSmoothing'] -and $manifest.PSObject.Properties['fontSmoothingType'])
        if ($recordsSmoothing) { $baselineSmoothing = $manifest }
        elseif (-not $UpdateBaselines) { throw "Baseline manifest does not record 'fontSmoothing' and 'fontSmoothingType'. Restore it from Git or review and regenerate the baselines." }
        if (-not $UpdateBaselines -and ($manifest.renderProfile -cne 'classic-96dpi' -or ($manifest.fixtures -join '|') -cne ($names -join '|'))) { throw 'Baseline manifest does not match the expected visual fixture inventory.' }
    }
    $sessionSmoothing = [pscustomobject]@{ fontSmoothing = [bool]$renderReport.fontSmoothing; fontSmoothingType = [int]$renderReport.fontSmoothingType }
    $smoothingMatches = Test-FontSmoothingMatch $baselineSmoothing $sessionSmoothing
    $baselineName = Get-FontSmoothingName $baselineSmoothing
    $sessionName = Get-FontSmoothingName $sessionSmoothing
    $pixelComparison.baselineFontSmoothing = $baselineName
    $pixelComparison.sessionFontSmoothing = $sessionName
    $mismatchText = "The visual baselines were captured with font smoothing '$baselineName' but this Windows session reports '$sessionName' (SystemInformation.IsFontSmoothingEnabled=$($sessionSmoothing.fontSmoothing), FontSmoothingType=$($sessionSmoothing.fontSmoothingType))."

    if ($UpdateBaselines) {
        if ($failures.Count) { throw 'Cannot update baselines while layout or interaction assertions fail.' }
        if (-not $smoothingMatches) { throw "Refusing to update baselines. $mismatchText Text pixels differ across font-smoothing settings. Switch this account to the baseline font-smoothing profile and rerun; the harness never changes desktop settings." }
        [void][IO.Directory]::CreateDirectory($baselines)
        foreach ($name in $names) { Copy-Item -LiteralPath (Join-Path $output "actual\$name.png") -Destination (Join-Path $baselines "$name.png") -Force }
        $manifestLines = @(
            '{',
            '  "renderProfile": "classic-96dpi",',
            ('  "fontSmoothing": ' + ([string]$sessionSmoothing.fontSmoothing).ToLowerInvariant() + ','),
            ('  "fontSmoothingType": ' + $sessionSmoothing.fontSmoothingType + ','),
            ('  "fontSmoothingName": "' + $sessionName + '",'),
            '  "fixtures": [',
            (($names | ForEach-Object { '    "' + $_ + '"' }) -join ",`n"),
            '  ]',
            '}'
        )
        [IO.File]::WriteAllText($manifestPath, (($manifestLines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
        Write-Host 'Baselines updated. Review all nine PNGs and commit intentional changes.'
        $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        $manifestExists = $true
    }
    if (-not $manifestExists) { throw 'Visual baselines are missing. Restore them from Git or explicitly run -UpdateBaselines and review the images.' }
    if ($manifest.renderProfile -cne 'classic-96dpi' -or ($manifest.fixtures -join '|') -cne ($names -join '|')) { throw 'Baseline manifest does not match the expected visual fixture inventory.' }

    $pixelComparison.fontSmoothingMatchesBaseline = $smoothingMatches
    if ($smoothingMatches -or $pixelRequired) { $pixelComparison.status = 'compared' }
    else {
        $pixelComparison.status = 'skipped'
        $pixelComparison.reason = "$mismatchText Text pixels differ across font-smoothing settings."
        Write-Warning ("PIXEL COMPARISON SKIPPED: $($pixelComparison.reason) The 9 screenshot comparisons were NOT performed, so this run is not pixel-verified. " +
            "Layout, interaction, and image-comparer self-test assertions still ran. Use -RequirePixelComparison to make this a failure, or switch this account to '$baselineName' font smoothing to compare pixels.")
    }

    $failuresBeforePixels = $failures.Count
    foreach ($name in $names) {
        $expected = Join-Path $baselines "$name.png"
        $actual = Join-Path $output "actual\$name.png"
        if (-not (Test-Path -LiteralPath $expected) -or -not (Test-Path -LiteralPath $actual)) {
            $failures.Add("${name}: expected or actual screenshot is missing.")
            continue
        }
        Copy-Item -LiteralPath $expected -Destination (Join-Path $output "expected\$name.png")
        if ($pixelComparison.status -ne 'compared') { continue }
        $comparisonPath = Join-Path $output "diff\$name.json"
        $compareExit = Invoke-BoundedProcess $comparer @($expected, $actual, (Join-Path $output "diff\$name.png"), $comparisonPath) -TimeoutSeconds 30
        $comparison = Get-Content -LiteralPath $comparisonPath -Raw | ConvertFrom-Json
        $comparisons.Add([pscustomobject]@{ name = $name; exitCode = $compareExit; comparison = $comparison })
        if ($compareExit -ne 0 -or -not $comparison.passed) { $failures.Add("${name}: $($comparison.reason)") }
    }
    if ($pixelComparison.status -eq 'compared' -and -not $smoothingMatches) {
        if ($failures.Count -gt $failuresBeforePixels) {
            $pixelComparison.note = 'Pixel comparison failed while the reported font smoothing differs from the baseline profile.'
            # Lead with the likely cause; the per-fixture results follow.
            $failures.Insert(0, "Pixel comparison failed and this session's font smoothing differs from the baseline profile, which probably explains the text-pixel differences. $mismatchText To fix it, run in a session whose font smoothing is '$baselineName' (on Windows: Adjust ClearType text, or Performance Options > Smooth edges of screen fonts), then rerun; the harness never changes desktop settings. Per-fixture results follow.")
        }
        else {
            $pixelComparison.note = "All pixel comparisons passed even though the reported font smoothing differs from the baseline profile. $mismatchText"
            Write-Host "INFO: pixels matched despite the reported font-smoothing difference (baseline '$baselineName', session reports '$sessionName'). Recorded in report.json and index.html."
        }
    }
}
catch { $failures.Add($_.Exception.Message) }
finally {
    $pixelSkipped = ($pixelComparison.status -ne 'compared')
    $report = [ordered]@{ passed = ($failures.Count -eq 0); pixelComparison = $pixelComparison; baselineUpdate = [bool]$UpdateBaselines; render = $renderReport; comparisons = @($comparisons.ToArray()); failures = @($failures.ToArray()) }
    $report | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath (Join-Path $output 'report.json') -Encoding UTF8
    $html = New-Object Text.StringBuilder
    [void]$html.AppendLine('<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Monitor Tools visual tests</title><style>body{font:16px system-ui;margin:2rem;background:#f4f5f7;color:#17202a}section{background:white;padding:1rem;margin:1rem 0}figure{margin:0;min-width:0}img{max-width:100%;border:1px solid #aaa} .images{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:1rem}pre{white-space:pre-wrap;color:#a11}a{color:#145da0}.skipped{background:#fff3cd;border:2px solid #b58100;padding:1rem;font-weight:600}.note{background:#e8f1fb;border:1px solid #145da0;padding:1rem}</style><h1>Monitor Tools visual tests</h1><p>Expected, actual, and highlighted differences. Classic controls at 96 DPI; synthetic monitor data.</p><p><a href="report.json">Machine-readable results</a></p>')
    $heading = if ($failures.Count) { 'FAIL' } elseif ($pixelSkipped) { 'PASS (layout and interaction only; PIXEL COMPARISON SKIPPED)' } else { 'PASS' }
    [void]$html.AppendLine('<h2>' + $heading + '</h2>')
    if ($pixelSkipped) {
        $skipText = if ($pixelComparison.reason) { [string]$pixelComparison.reason } else { 'The pixel comparison did not run.' }
        [void]$html.AppendLine('<p class="skipped">Pixel comparison status: ' + [Net.WebUtility]::HtmlEncode([string]$pixelComparison.status) + '. No screenshot was compared against its baseline, so there are no difference images and this run is not pixel-verified. ' + [Net.WebUtility]::HtmlEncode($skipText) + '</p>')
    }
    if ($pixelComparison.note) { [void]$html.AppendLine('<p class="note">Font smoothing: ' + [Net.WebUtility]::HtmlEncode([string]$pixelComparison.note) + '</p>') }
    foreach ($failure in $failures) { [void]$html.AppendLine('<pre>' + [Net.WebUtility]::HtmlEncode($failure) + '</pre>') }
    $kinds = if ($pixelSkipped) { @('expected', 'actual') } else { @('expected', 'actual', 'diff') }
    foreach ($name in $names) {
        [void]$html.AppendLine("<section><h2>$name</h2><div class=`"images`">")
        foreach ($kind in $kinds) { [void]$html.AppendLine("<figure><figcaption>$kind</figcaption><a href=`"$kind/$name.png`"><img alt=`"$kind $name`" src=`"$kind/$name.png`"></a></figure>") }
        [void]$html.AppendLine('</div></section>')
    }
    [void]$html.AppendLine('</html>')
    [IO.File]::WriteAllText((Join-Path $output 'index.html'), $html.ToString())
}
Write-Host "Visual report: $(Join-Path $output 'index.html')"
if ($failures.Count) { throw "Visual integration tests failed:`n$($failures -join "`n")" }
if ($pixelComparison.status -ne 'compared') {
    Write-Output "PASS (PIXEL COMPARISON SKIPPED): $($names.Count) visual fixtures passed layout/interaction assertions and image-comparison self-tests; no screenshot was compared against its baseline ($($pixelComparison.reason))"
}
else { Write-Output "PASS: $($names.Count) visual integration fixtures, layout/interaction assertions, and image-comparison self-tests." }
