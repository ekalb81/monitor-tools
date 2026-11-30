[CmdletBinding()]
param([string]$ExecutablePath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ExecutablePath)) {
    $ExecutablePath = Join-Path $repo 'dist\Setup.exe'
}
$ExecutablePath = [IO.Path]::GetFullPath($ExecutablePath)
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = $ExecutablePath
$start.Arguments = '--verify-package'
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
$process = [Diagnostics.Process]::new()
$process.StartInfo = $start
try {
    if (-not $process.Start()) { throw 'Setup package verification could not start.' }
    if (-not $process.WaitForExit(30000)) {
        $process.Kill()
        $process.WaitForExit()
        throw 'Setup package verification timed out.'
    }
    if ($process.ExitCode -ne 0) { throw "Setup package verification failed ($($process.ExitCode))." }
    Write-Output 'PASS: packaged executable extracts and verifies its required runtime files without hardware discovery'
}
finally { $process.Dispose() }

# The embedded application manifest carries the release version, like the assembly attributes.
$version = (Get-Content -LiteralPath (Join-Path $repo 'VERSION') -Raw).Trim()
$assemblyVersion = "$version.0"
$executableBytes = [IO.File]::ReadAllBytes($ExecutablePath)
$executableText = [Text.Encoding]::GetEncoding(28591).GetString($executableBytes)
$identity = [regex]::Match($executableText, '<assemblyIdentity\b[^>]*\bname="MonitorTools\.Setup"[^>]*/>')
if (-not $identity.Success) { throw 'Setup.exe does not embed the MonitorTools.Setup application manifest.' }
$manifestVersion = [regex]::Match($identity.Value, '\bversion="([^"]+)"').Groups[1].Value
if ($manifestVersion -cne $assemblyVersion) { throw "Embedded manifest version '$manifestVersion' does not match VERSION ($assemblyVersion)." }
$fileVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($ExecutablePath).FileVersion
if ($fileVersion -cne $assemblyVersion) { throw "File version '$fileVersion' does not match VERSION ($assemblyVersion)." }
$template = [IO.File]::ReadAllText((Join-Path $repo 'installer\setup.manifest'))
if ($template -notmatch '<assemblyIdentity\b[^>]*\bname="MonitorTools\.Setup"') { throw 'The manifest template lost its assembly identity.' }
Write-Output "PASS: embedded setup manifest and file version match VERSION ($assemblyVersion)"

# The payload holds runtime files and user documentation only, all of them tracked by git.
Add-Type -AssemblyName System.IO.Compression
$assembly = [Reflection.Assembly]::Load($executableBytes)
$payload = $assembly.GetManifestResourceStream('MonitorTools.Payload.zip')
if ($null -eq $payload) { throw 'Setup.exe has no payload resource.' }
$archive = [IO.Compression.ZipArchive]::new($payload, [IO.Compression.ZipArchiveMode]::Read)
try { $entries = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') }) }
finally { $archive.Dispose(); $payload.Dispose() }
foreach ($required in @('Install.ps1', 'Repair.ps1', 'Uninstall.ps1', 'MonitorTools.Common.ps1', 'Switch-MonitorInput.ps1',
        'Detect-Monitors.ps1', 'README.md', 'VERSION', 'app/MonitorTools.exe', 'app/MonitorTools.Worker.exe')) {
    if ($entries -notcontains $required) { throw "The payload is missing '$required'." }
}
$forbidden = @($entries | Where-Object { $_ -like 'tests/*' -or $_ -eq 'AGENTS.md' -or $_ -eq 'app/Invoke-TrayCommand.ps1' -or $_ -like '*.cs' })
if ($forbidden.Count -gt 0) { throw "The payload ships developer files: $($forbidden -join ', ')" }
$git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -ne $git) {
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $listing = & $git.Source -C $repo ls-files -z 2>$null; $gitExit = $LASTEXITCODE }
    finally { $ErrorActionPreference = $previousPreference }
    if ($gitExit -eq 0) {
        $tracked = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($path in ((@($listing) -join "`0") -split "`0")) { if ($path) { [void]$tracked.Add($path) } }
        $builtOrRelocated = @('app/MonitorTools.exe', 'app/MonitorTools.Worker.exe', 'Detect-Monitors.ps1')
        $untracked = @($entries | Where-Object { $builtOrRelocated -notcontains $_ -and -not $tracked.Contains($_) })
        if ($untracked.Count -gt 0) { throw "The payload ships files that are not tracked by git: $($untracked -join ', ')" }
    }
}
Write-Output "PASS: payload contains $($entries.Count) runtime and documentation files, no tests or contributor files"
