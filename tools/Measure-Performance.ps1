# Synthetic start-up benchmark for the PowerShell engine: process start, interop compile versus precompiled load,
# and a warm mocked inventory. It never calls a native monitor API. Results go to build\performance-review (ignored).
[CmdletBinding()]
param([ValidateSet('Parent','Empty','Compile','Load','Warm')][string]$Mode = 'Parent')
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$work = Join-Path $repo 'build\performance-review'
[void][IO.Directory]::CreateDirectory($work)
$definitions = @('DdcCiNativeV3','MonitorIdentityNativeV1')
if ($Mode -eq 'Empty') { exit 0 }
if ($Mode -eq 'Compile') {
    foreach ($name in $definitions) { Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $work "$name.cs"))) }
    exit 0
}
if ($Mode -eq 'Load') {
    foreach ($name in $definitions) { Add-Type -Path (Join-Path $work "$name.dll") }
    exit 0
}
if ($Mode -eq 'Warm') {
    . (Join-Path $repo 'MonitorTools.Common.ps1')
    Add-Type -Path (Join-Path $repo 'tests\MockDdcCi.cs')
    $raw = [IO.File]::ReadAllText((Join-Path $repo 'Switch-MonitorInput.ps1'))
    if (-not $raw.Contains('public static class DdcCiNativeV3') -or -not $raw.Contains('public static class MonitorIdentityNativeV1')) { throw 'Mock markers changed.' }
    $mock = $raw.Replace('DdcCiNativeV3','MockDdcCiForTests').Replace('MonitorIdentityNativeV1','MockMonitorIdentityForTests')
    if ($mock.Contains('DdcCiNativeV3') -or $mock.Contains('MonitorIdentityNativeV1')) { throw 'Unsafe mock replacement.' }
    $engine = [scriptblock]::Create($mock)
    $env:MONITOR_TOOLS_LOG_DIRECTORY = Join-Path $work 'logs'
    # Give retention its normal steady-state 100 records, entirely in this artifact folder.
    1..100 | ForEach-Object { Write-MonitorToolsOperation -Record @{ Kind = 'Synthetic performance sample' } }
    $times = @()
    1..25 | ForEach-Object {
        [MockDdcCiForTests]::Reset(3)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        & $engine -List -PassThru -ConfigPath (Join-Path $repo 'monitor-profiles.json') | Out-Null
        $clock.Stop()
        if ([MockDdcCiForTests]::Writes.Count -ne 0) { throw 'Unexpected mock write.' }
        $times += $clock.Elapsed.TotalMilliseconds
    }
    [ordered]@{ mode = 'Warm mocked inventory, three monitors, logging on'; milliseconds = @($times | Select-Object -Skip 5) } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $work 'warm.json')
    exit 0
}

# Extract and compile the real interop declarations, without invoking any native method.
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo 'Switch-MonitorInput.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw $errors[0] }
foreach ($name in $definitions) {
    $blocks = @($ast.FindAll({ param($node)
        $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value.Contains("public static class $name")
    }, $true))
    if ($blocks.Count -ne 1) { throw "Expected one native declaration for $name." }
    $source = Join-Path $work "$name.cs"
    [IO.File]::WriteAllText($source, $blocks[0].Value)
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $compiler /nologo /target:library "/out:$(Join-Path $work "$name.dll")" $source
    if ($LASTEXITCODE -ne 0) { throw 'Interop declaration compilation failed.' }
}
$hostPath = (Get-Process -Id $PID).Path
$samples = @()
foreach ($iteration in 1..9) {
    foreach ($scenario in @('Empty','Compile','Load')) {
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $hostPath
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -Mode ' + $scenario
        $info.UseShellExecute = $false; $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $process = [Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(15000)) { $process.Kill(); throw 'Benchmark process timed out.' }
        $clock.Stop(); $stderr.Wait(); $stdout.Wait()
        $code = $process.ExitCode; $process.Dispose()
        if ($code -ne 0) { throw $stderr.Result }
        if ($iteration -gt 2) { $samples += [pscustomobject]@{ scenario = $scenario; milliseconds = $clock.Elapsed.TotalMilliseconds } }
    }
}
& $hostPath -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Mode Warm
if ($LASTEXITCODE -ne 0) { throw 'Warm benchmark failed.' }
function Summarize([string]$Name, [double[]]$Values) {
    $sorted = @($Values | Sort-Object)
    [pscustomobject]@{ Scenario = $Name; Samples = $sorted.Count; MedianMs = [math]::Round($sorted[[int][math]::Floor($sorted.Count/2)],1); MinMs = [math]::Round($sorted[0],1); MaxMs = [math]::Round($sorted[-1],1) }
}
$summary = @(foreach ($name in @('Empty','Compile','Load')) { Summarize $name @($samples | Where-Object scenario -eq $name | ForEach-Object milliseconds) })
$warm = Get-Content -LiteralPath (Join-Path $work 'warm.json') -Raw | ConvertFrom-Json
$summary += Summarize $warm.mode $warm.milliseconds
$report = [ordered]@{ commit = (& git -C $repo rev-parse HEAD); powerShell = [string]$PSVersionTable.PSVersion; nativeCallsInvoked = $false; summary = $summary; samples = $samples; warm = $warm }
$report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $work 'results.json')
$summary | Format-Table -AutoSize
