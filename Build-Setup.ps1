<#
.SYNOPSIS
Builds dist\Setup.exe, the tray, and the worker.

.DESCRIPTION
The payload is assembled from files tracked by git only, so untracked local files cannot ship.
Without git, or outside a git checkout, the build stops with an error; pass -AllowUntrackedFiles to
package the working-directory files instead (only for a clean source export you have reviewed).
#>
[CmdletBinding()]
param(
    [string]$OutputPath,
    [string]$SigningCertificateThumbprint,
    [string]$TimestampServer = 'http://timestamp.digicert.com',
    [switch]$AllowUntrackedFiles
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-CompilerPath {
    foreach ($framework in @('Framework64', 'Framework')) {
        $candidate = Join-Path ([Environment]::GetFolderPath('Windows')) "Microsoft.NET\$framework\v4.0.30319\csc.exe"
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    throw 'The Windows .NET Framework C# compiler was not found.'
}

function Assert-BuildChild {
    param([string]$Path, [string]$BuildRoot)
    $resolved = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetFullPath($BuildRoot).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to modify a path outside the build directory: $resolved"
    }
}

function Sign-File {
    param([string]$Path, [System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    $signature = Set-AuthenticodeSignature -FilePath $Path -Certificate $Certificate -HashAlgorithm SHA256 -TimestampServer $TimestampServer
    if ($signature.Status -ne 'Valid') { throw "Signing failed for '$Path': $($signature.StatusMessage)" }
}

function Get-Sha256 {
    param([string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose(); $stream.Dispose() }
}

function Get-TrackedFiles {
    param([string]$Root)
    # Returns repository-relative paths (forward slashes) of files in the git index, or $null when
    # git or the repository is unavailable.
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $git) { return $null }
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $inside = & $git.Source -C $Root rev-parse --is-inside-work-tree 2>$null
        if ($LASTEXITCODE -ne 0 -or [string]$inside -ne 'true') { return $null }
        # Paths are relative to $Root; -z avoids quoting of unusual names.
        $listing = & $git.Source -C $Root ls-files -z 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
    }
    finally { $ErrorActionPreference = $previousPreference }
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in ((@($listing) -join "`0") -split "`0")) {
        if (-not [string]::IsNullOrWhiteSpace($entry)) { [void]$set.Add($entry) }
    }
    return ,$set
}

function New-StampedManifest {
    param(
        [Parameter(Mandatory = $true)][string]$TemplatePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [Parameter(Mandatory = $true)][string]$AssemblyVersion
    )
    [xml]$manifestXml = [IO.File]::ReadAllText($TemplatePath)
    $identity = @($manifestXml.DocumentElement.ChildNodes | Where-Object { $_.LocalName -eq 'assemblyIdentity' })
    if ($identity.Count -ne 1) { throw "$TemplatePath must contain exactly one assemblyIdentity element." }
    $identity[0].SetAttribute('version', $AssemblyVersion)
    $manifestSettings = New-Object System.Xml.XmlWriterSettings
    $manifestSettings.Encoding = New-Object System.Text.UTF8Encoding($false)
    $manifestSettings.Indent = $false
    $manifestWriter = [System.Xml.XmlWriter]::Create($DestinationPath, $manifestSettings)
    try { $manifestXml.Save($manifestWriter) }
    finally { $manifestWriter.Dispose() }
    return $DestinationPath
}

$compiler = Get-CompilerPath
$buildDirectory = Join-Path $PSScriptRoot 'build'
$outputDirectory = Join-Path $PSScriptRoot 'dist'
$payloadRoot = Join-Path $buildDirectory 'payload-root'
[void][IO.Directory]::CreateDirectory($buildDirectory)
[void][IO.Directory]::CreateDirectory($outputDirectory)
Assert-BuildChild $payloadRoot $buildDirectory
if (Test-Path -LiteralPath $payloadRoot) { Remove-Item -LiteralPath $payloadRoot -Recurse -Force }
[void][IO.Directory]::CreateDirectory($payloadRoot)

$version = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VERSION') -Raw).Trim()
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "VERSION must contain a semantic version; received '$version'." }
$assemblyVersion = "$version.0"
$assemblyInfo = Join-Path $buildDirectory 'AssemblyInfo.cs'
$assemblySource = @"
using System.Reflection;
[assembly: AssemblyTitle("Monitor Tools")]
[assembly: AssemblyProduct("Monitor Tools")]
[assembly: AssemblyCompany("Monitor Tools")]
[assembly: AssemblyVersion("$assemblyVersion")]
[assembly: AssemblyFileVersion("$assemblyVersion")]
"@
[IO.File]::WriteAllText($assemblyInfo, $assemblySource)

$certificate = $null
if (-not [string]::IsNullOrWhiteSpace($SigningCertificateThumbprint)) {
    $normalizedThumbprint = $SigningCertificateThumbprint.Replace(' ', '').ToUpperInvariant()
    $certificate = Get-ChildItem Cert:\CurrentUser\My | Where-Object Thumbprint -eq $normalizedThumbprint | Select-Object -First 1
    if ($null -eq $certificate) { throw "Signing certificate '$normalizedThumbprint' was not found in Cert:\CurrentUser\My." }
    if (-not $certificate.HasPrivateKey) { throw 'The signing certificate does not have an accessible private key.' }
}

$tracked = Get-TrackedFiles -Root $PSScriptRoot
if ($null -eq $tracked -and -not $AllowUntrackedFiles) {
    throw 'Build-Setup.ps1 packages only files tracked by git, but git or the repository is unavailable. Build from a git checkout, or pass -AllowUntrackedFiles to package the working-directory files after reviewing them.'
}
if ($null -eq $tracked) { Write-Warning 'Packaging working-directory files without git: untracked local files may be included.' }

$compiledInputs = @(
    'app\Tray.cs', 'app\WorkerClient.cs', 'installer\Setup.cs',
    'installer\setup.manifest', 'app\tray.manifest', 'app\worker.manifest'
)
foreach ($name in $compiledInputs) {
    $source = Join-Path $PSScriptRoot $name
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Build input '$name' is missing." }
    if ($null -ne $tracked -and -not $tracked.Contains($name.Replace('\', '/'))) {
        throw "Build input '$name' is not tracked by git. Add it to the repository before building."
    }
}

$trayManifest = New-StampedManifest -TemplatePath (Join-Path $PSScriptRoot 'app\tray.manifest') `
    -DestinationPath (Join-Path $buildDirectory 'tray.manifest') -AssemblyVersion $assemblyVersion
$workerManifest = New-StampedManifest -TemplatePath (Join-Path $PSScriptRoot 'app\worker.manifest') `
    -DestinationPath (Join-Path $buildDirectory 'worker.manifest') -AssemblyVersion $assemblyVersion
$stampedManifest = New-StampedManifest -TemplatePath (Join-Path $PSScriptRoot 'installer\setup.manifest') `
    -DestinationPath (Join-Path $buildDirectory 'setup.manifest') -AssemblyVersion $assemblyVersion

$traySource = Join-Path $PSScriptRoot 'app\Tray.cs'
$trayDirectory = Join-Path $payloadRoot 'app'
[void][IO.Directory]::CreateDirectory($trayDirectory)
$trayExecutable = Join-Path $trayDirectory 'MonitorTools.exe'
& $compiler /nologo /target:winexe /optimize+ /platform:anycpu "/out:$trayExecutable" `
    /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll `
    "/win32manifest:$trayManifest" `
    $assemblyInfo $traySource (Join-Path $PSScriptRoot 'app\WorkerClient.cs')
if ($LASTEXITCODE -ne 0) { throw "Tray compilation failed ($LASTEXITCODE)." }
if ($null -ne $certificate) { Sign-File $trayExecutable $certificate }

$workerExecutable = Join-Path $trayDirectory 'MonitorTools.Worker.exe'
if ($null -ne $tracked) {
    $engineSources = @(
        $tracked |
            Where-Object { $_.StartsWith('engine/', [StringComparison]::OrdinalIgnoreCase) -and $_.EndsWith('.cs', [StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object |
            ForEach-Object { Join-Path $PSScriptRoot ($_.Replace('/', '\')) } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
    )
    $notTrackedEngine = @(& git -C $PSScriptRoot ls-files --others --exclude-standard -- engine)
    if ($LASTEXITCODE -eq 0 -and $notTrackedEngine.Count -gt 0) {
        Write-Warning ("Not compiling untracked files under engine (use 'git add' to include them): " + ($notTrackedEngine -join ', '))
    }
}
else {
    $engineSources = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'engine') -Filter '*.cs' -File | Sort-Object Name | ForEach-Object FullName)
}
if ($engineSources.Count -eq 0) { throw 'No engine C# sources were found.' }
& $compiler /nologo /target:exe /optimize+ /platform:anycpu "/out:$workerExecutable" `
    /reference:System.Web.Extensions.dll /reference:System.Core.dll `
    "/win32manifest:$workerManifest" `
    $assemblyInfo $engineSources
if ($LASTEXITCODE -ne 0) { throw "Worker compilation failed ($LASTEXITCODE)." }
if ($null -ne $certificate) { Sign-File $workerExecutable $certificate }

# Runtime files and user documentation only: contributor files and tests are not installed.
$names = @(
    'Switch-MonitorInput.ps1', 'Run-Profile.ps1', 'Install-ProfileHotkeys.ps1', 'Install.ps1',
    'Repair.ps1', 'Uninstall.ps1', 'MonitorTools.Common.ps1', 'Export-Diagnostics.ps1',
    'monitor-compatibility.json', 'VERSION', 'Setup.cmd', 'This-PC.cmd', 'Other-PC.cmd',
    'Switch-To-This-PC.cmd', 'Switch-To-Other-PC.cmd', 'README.md', 'TESTING-NOTES.md', 'LICENSE',
    'installer\Detect-Monitors.ps1'
)
$folders = @('docs', 'examples')
$payloadFiles = New-Object System.Collections.Generic.List[string]
foreach ($name in $names) {
    $source = Join-Path $PSScriptRoot $name
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Build input '$name' is missing." }
    if ($null -ne $tracked -and -not $tracked.Contains($name.Replace('\', '/'))) { throw "Build input '$name' is not tracked by git. Add it to the repository before building." }
    $payloadFiles.Add($name)
}
foreach ($folder in $folders) {
    if ($null -ne $tracked) {
        $prefix = $folder + '/'
        foreach ($path in @($tracked | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)) {
            # A file deleted locally but still in the index is not shipped.
            if (Test-Path -LiteralPath (Join-Path $PSScriptRoot $path) -PathType Leaf) { $payloadFiles.Add($path.Replace('/', '\')) }
        }
    }
    else {
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot $folder) -Recurse -File)) {
            $payloadFiles.Add($file.FullName.Substring($PSScriptRoot.Length).TrimStart('\', '/'))
        }
    }
}
if ($null -ne $tracked) {
    # A new file that git does not track yet is left out. Say so rather than omitting it silently.
    $notTracked = @(& git -C $PSScriptRoot ls-files --others --exclude-standard -- $folders)
    if ($LASTEXITCODE -eq 0 -and $notTracked.Count -gt 0) {
        Write-Warning ("Not packaged because git does not track them yet (use 'git add' to ship them): " + ($notTracked -join ', '))
    }
}
foreach ($relative in $payloadFiles) {
    # The setup window expects the detection helper beside Install.ps1.
    $target = if ($relative -eq 'installer\Detect-Monitors.ps1') { 'Detect-Monitors.ps1' } else { $relative }
    $destination = Join-Path $payloadRoot $target
    Assert-BuildChild $destination $payloadRoot
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot $relative) -Destination $destination -Force
}

if ($null -ne $certificate) {
    foreach ($script in @(Get-ChildItem -LiteralPath $payloadRoot -Recurse -File -Filter '*.ps1')) {
        Sign-File $script.FullName $certificate
    }
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$payloadPath = Join-Path $buildDirectory 'payload.zip'
$stream = [IO.File]::Open($payloadPath, [IO.FileMode]::Create)
$archive = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($file in @(Get-ChildItem -LiteralPath $payloadRoot -Recurse -File)) {
        $relative = $file.FullName.Substring($payloadRoot.Length + 1).Replace('\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.FullName, $relative)
    }
}
finally { $archive.Dispose(); $stream.Dispose() }

$executable = if ([string]::IsNullOrWhiteSpace($OutputPath)) { Join-Path $outputDirectory 'Setup.exe' }
else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath) }
[void][IO.Directory]::CreateDirectory((Split-Path -Parent $executable))
& $compiler /nologo /target:winexe /optimize+ /platform:anycpu "/out:$executable" `
    /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll `
    /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll `
    "/win32manifest:$stampedManifest" `
    "/resource:$payloadPath,MonitorTools.Payload.zip" $assemblyInfo (Join-Path $PSScriptRoot 'installer\Setup.cs')
if ($LASTEXITCODE -ne 0) { throw "Setup compilation failed ($LASTEXITCODE)." }
if ($null -ne $certificate) { Sign-File $executable $certificate }

$publishedTray = Join-Path (Split-Path -Parent $executable) 'MonitorTools.exe'
Copy-Item -LiteralPath $trayExecutable -Destination $publishedTray -Force
$publishedWorker = Join-Path (Split-Path -Parent $executable) 'MonitorTools.Worker.exe'
Copy-Item -LiteralPath $workerExecutable -Destination $publishedWorker -Force

$checksumPath = Join-Path (Split-Path -Parent $executable) 'SHA256SUMS.txt'
$setupHash = Get-Sha256 -Path $executable
$trayHash = Get-Sha256 -Path $publishedTray
$workerHash = Get-Sha256 -Path $publishedWorker
[IO.File]::WriteAllText($checksumPath,
    "$setupHash  $([IO.Path]::GetFileName($executable))`r`n$trayHash  $([IO.Path]::GetFileName($publishedTray))`r`n$workerHash  $([IO.Path]::GetFileName($publishedWorker))`r`n")
[pscustomobject]@{
    Setup = $executable
    Version = $version
    SHA256 = $setupHash
    Tray = $publishedTray
    Worker = $publishedWorker
    Signed = ($null -ne $certificate)
    Checksums = $checksumPath
    Manifest = $stampedManifest
}
