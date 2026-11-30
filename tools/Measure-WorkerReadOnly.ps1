# Times ping and inventory requests against the built worker and checks that its monitor IDs match the
# PowerShell engine. It reads the real monitors (inventory only) and never writes a VCP value.
# Run Build-Setup.ps1 first. Results go to build\worker-performance (ignored).
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$output = Join-Path $repo 'build\worker-performance'
$workerPath = Join-Path $repo 'build\payload-root\app\MonitorTools.Worker.exe'
if (-not [IO.File]::Exists($workerPath)) { throw 'Build the worker first: powershell -NoProfile -ExecutionPolicy Bypass -File .\Build-Setup.ps1' }
[void][IO.Directory]::CreateDirectory($output)
$env:MONITOR_TOOLS_LOG_DIRECTORY = Join-Path $output 'logs'
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = $workerPath
$parent = Get-Process -Id $PID
$start.Arguments = '--parent ' + $PID + ' --parent-start ' + $parent.StartTime.ToUniversalTime().Ticks
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
$process = [Diagnostics.Process]::new()
$process.StartInfo = $start
$clock = [Diagnostics.Stopwatch]::StartNew()
try {
    [void]$process.Start()
    $errors = $process.StandardError.ReadToEndAsync()
    function Invoke-ReadOnlyRequest {
        param([ValidateSet('ping','list')][string]$Action)
        $requestId = [Guid]::NewGuid().ToString('N')
        $process.StandardInput.WriteLine((@{ id = $requestId; action = $Action } | ConvertTo-Json -Compress))
        $process.StandardInput.Flush()
        $pending = $process.StandardOutput.ReadLineAsync()
        if (-not $pending.Wait(20000)) { throw 'Read-only worker measurement timed out.' }
        $response = $pending.Result | ConvertFrom-Json
        if (-not $response.success -or $response.id -ne $requestId) { throw ('Worker error: ' + $response.error) }
        return $response.payload
    }
    [void](Invoke-ReadOnlyRequest ping)
    $clock.Stop()
    $startupMs = $clock.Elapsed.TotalMilliseconds
    $measurements = @()
    foreach ($action in @('ping','list')) {
        for ($i = 0; $i -lt 12; $i++) {
            $clock.Restart()
            $payload = Invoke-ReadOnlyRequest $action
            $clock.Stop()
            if ($i -ge 2) { $measurements += [pscustomobject]@{ action=$action; milliseconds=$clock.Elapsed.TotalMilliseconds } }
            if ($action -eq 'list') { $workerRows = ConvertFrom-Json -InputObject $payload }
        }
    }
    # The original script only lists; it never calls SetVCPFeature in this parameter set.
    $legacyRows = @(& (Join-Path $repo 'Switch-MonitorInput.ps1') -List -PassThru)
    $legacyIds = @($legacyRows.StableId | Sort-Object)
    $workerIds = @($workerRows.StableId | Sort-Object)
    if (($legacyIds -join ',') -ne ($workerIds -join ',')) { throw 'Compiled worker IDs do not match the script inventory.' }
    $summary = @(foreach ($action in @('ping','list')) {
        $times = @($measurements | Where-Object action -eq $action | ForEach-Object milliseconds | Sort-Object)
        [pscustomobject]@{ action=$action; samples=$times.Count; medianMs=[Math]::Round(($times[4]+$times[5])/2,2); minMs=[Math]::Round($times[0],2); maxMs=[Math]::Round($times[-1],2) }
    })
    $report = [ordered]@{
        hardwareWrites=$false; monitorCount=$workerRows.Count; identitiesMatch=$true
        firstPingIncludingStartupMs=[Math]::Round($startupMs,2); summary=$summary; measurements=$measurements
        note='Read-only hardware inventory; warm round trips include PowerShell benchmark caller serialization. Not monitor switch latency.'
    }
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $output 'results.json')
    $report | ConvertTo-Json -Depth 2
}
finally {
    try { $process.StandardInput.Close() } catch { }
    try { if (-not $process.WaitForExit(3000)) { $process.Kill(); [void]$process.WaitForExit(5000) } } catch { }
    $process.Dispose(); $parent.Dispose()
}
