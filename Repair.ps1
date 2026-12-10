[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$VerifyOnly,
    [switch]$Quiet,
    [Parameter(DontShow = $true)][string]$TestLaunchRecordPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$manifestPath = Join-Path $PSScriptRoot 'install-manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'The installation manifest is missing.' }
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
if ($null -eq $manifest -or $null -eq $manifest.PSObject.Properties['product'] -or [string]$manifest.product -cne 'Monitor Tools') {
    throw 'Refusing to repair because the installation manifest is not a Monitor Tools manifest.'
}
function Get-Sha256 {
    param([string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '') }
    finally { $algorithm.Dispose(); $stream.Dispose() }
}
function Format-CommandLineArgument {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value) { $Value = '' }
    $escaped = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}
$rootPrefix = [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') + '\'
$setupPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'Setup.exe'))
$setupInManifest = $false
$setupFailed = $false
$expectedSetupSha = $null
$problems = New-Object System.Collections.Generic.List[string]
$manifestFiles = if ($null -ne $manifest.PSObject.Properties['files'] -and $null -ne $manifest.files) { @($manifest.files) } else { @() }
foreach ($entry in $manifestFiles) {
    $relativePath = if ($null -ne $entry -and $null -ne $entry.PSObject.Properties['path']) { [string]$entry.path } else { '' }
    if ([string]::IsNullOrWhiteSpace($relativePath)) {
        throw 'Refusing to verify a blank manifest path.'
    }
    if ([IO.Path]::IsPathRooted($relativePath)) {
        throw "Refusing to verify manifest path outside the application directory: '$relativePath'."
    }
    $path = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $relativePath))
    if (-not $path.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to verify manifest path outside the application directory: '$relativePath'."
    }
    $isSetup = $path.Equals($setupPath, [StringComparison]::OrdinalIgnoreCase)
    if ($isSetup) { $setupInManifest = $true }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $problems.Add("Missing: $relativePath")
        if ($isSetup) { $setupFailed = $true }
        continue
    }
    $expectedSha = if ($null -ne $entry.PSObject.Properties['sha256']) { [string]$entry.sha256 } else { '' }
    $hash = Get-Sha256 -Path $path
    if (-not $hash.Equals($expectedSha, [StringComparison]::OrdinalIgnoreCase)) {
        $problems.Add("Changed: $relativePath")
        if ($isSetup) { $setupFailed = $true }
    }
    elseif ($isSetup) {
        $expectedSetupSha = $expectedSha
    }
}
$setupVerified = $setupInManifest -and -not $setupFailed
if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) { $problems.Add('Missing: Setup.exe') }
elseif (-not $setupInManifest) { $problems.Add('Unverified: Setup.exe') }
if ($problems.Count -eq 0) {
    $version = if ($null -ne $manifest.PSObject.Properties['version']) { [string]$manifest.version } else { '' }
    if (-not $Quiet) { Write-Host "Monitor Tools $version is intact." }
    return
}
$problems | Write-Warning
if ($VerifyOnly) { throw "$($problems.Count) installed file(s) failed verification." }
if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
    throw 'Repair requires Setup.exe in the installed application directory. Download the same or a newer release and run it again.'
}
if (-not $setupVerified) {
    throw 'Refusing to run Setup.exe because it is missing from install-manifest.json or failed SHA-256 verification. Download the same or a newer release and run it again.'
}
if ($PSCmdlet.ShouldProcess($PSScriptRoot, 'Repair Monitor Tools from the embedded setup payload')) {
    $workerDirectory = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-repair-' + [Guid]::NewGuid().ToString('N'))
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    $resolvedWorker = [IO.Path]::GetFullPath($workerDirectory)
    if (-not $resolvedWorker.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path -Leaf $resolvedWorker) -notmatch '^monitor-tools-repair-[0-9a-f]{32}$') {
        throw 'Refusing to create an unexpected repair worker directory.'
    }
    try {
        [void][IO.Directory]::CreateDirectory($resolvedWorker)
        $workerSetup = Join-Path $resolvedWorker 'Setup.exe'
        Copy-Item -LiteralPath $setupPath -Destination $workerSetup -Force
        if (-not (Get-Sha256 -Path $workerSetup).Equals($expectedSetupSha, [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Refusing to run Setup.exe because the copied worker failed SHA-256 verification.'
        }
        $arguments = '--repair-target ' + (Format-CommandLineArgument -Value $PSScriptRoot)
        if (-not [string]::IsNullOrWhiteSpace($TestLaunchRecordPath)) {
            [IO.File]::WriteAllText($TestLaunchRecordPath, ([ordered]@{
                FilePath = $workerSetup; Arguments = $arguments; WorkerExisted = (Test-Path -LiteralPath $workerSetup)
            } | ConvertTo-Json))
        }
        else {
            $start = New-Object Diagnostics.ProcessStartInfo
            $start.FileName = $workerSetup
            $start.Arguments = $arguments
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
            $process = [Diagnostics.Process]::Start($start)
            try {
                $process.WaitForExit()
                if ($process.ExitCode -ne 0) { throw "Setup repair failed with exit code $($process.ExitCode)." }
            }
            finally { $process.Dispose() }
        }
    }
    finally {
        if (Test-Path -LiteralPath $resolvedWorker) { Remove-Item -LiteralPath $resolvedWorker -Recurse -Force }
    }
}
