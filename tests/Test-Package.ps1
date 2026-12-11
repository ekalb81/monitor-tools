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

function Assert-EmbeddedManifest {
    param(
        [byte[]]$Bytes,
        [string]$Label,
        [string]$IdentityName,
        [string]$ExpectedVersion,
        [string]$TemplateRelativePath,
        [string]$RepoRoot
    )
    $text = [Text.Encoding]::GetEncoding(28591).GetString($Bytes)
    $escapedName = [regex]::Escape($IdentityName)
    $identity = [regex]::Match($text, "<assemblyIdentity\b[^>]*\bname=""$escapedName""[^>]*/>")
    if (-not $identity.Success) { throw "$Label does not embed the $IdentityName application manifest." }
    $manifestVersion = [regex]::Match($identity.Value, '\bversion="([^"]+)"').Groups[1].Value
    if ($manifestVersion -cne $ExpectedVersion) {
        throw "$Label embedded manifest version '$manifestVersion' does not match VERSION ($ExpectedVersion)."
    }
    if ($text -notmatch '<supportedOS\b[^>]*\bId="\{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a\}"') {
        throw "$Label embedded manifest is missing the Windows 10/11 supportedOS GUID."
    }
    $templateText = [IO.File]::ReadAllText((Join-Path $RepoRoot $TemplateRelativePath))
    if ($templateText -notmatch "<assemblyIdentity\b[^>]*\bname=""$escapedName""") {
        throw "The manifest template '$TemplateRelativePath' lost its assembly identity."
    }
    if ($templateText -notmatch '<supportedOS\b[^>]*\bId="\{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a\}"') {
        throw "The manifest template '$TemplateRelativePath' is missing the Windows 10/11 supportedOS GUID."
    }
}

function Read-ZipEntryBytes {
    param([System.IO.Compression.ZipArchive]$Archive, [string]$EntryName)
    $entry = @($Archive.Entries | Where-Object { $_.FullName.Replace('\', '/') -ceq $EntryName }) | Select-Object -First 1
    if ($null -eq $entry) { throw "The payload is missing '$EntryName'." }
    $entryStream = $entry.Open()
    $buffer = New-Object System.IO.MemoryStream
    try {
        $entryStream.CopyTo($buffer)
        return $buffer.ToArray()
    }
    finally {
        $buffer.Dispose()
        $entryStream.Dispose()
    }
}

function Invoke-CapturedProcess {
    param([string]$FilePath, [string[]]$Arguments, [int]$TimeoutSeconds = 60)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $FilePath
    $start.Arguments = ($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' }
        else { $_ }
    }) -join ' '
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw "Process could not start: $FilePath" }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill()
            $process.WaitForExit()
            throw "Process timed out: $FilePath"
        }
        $stdoutTask.Wait()
        $stderrTask.Wait()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output = ($stdoutTask.Result + "`n" + $stderrTask.Result)
        }
    }
    finally { $process.Dispose() }
}

# The embedded application manifest carries the release version, like the assembly attributes.
$version = (Get-Content -LiteralPath (Join-Path $repo 'VERSION') -Raw).Trim()
$assemblyVersion = "$version.0"
$executableBytes = [IO.File]::ReadAllBytes($ExecutablePath)
Assert-EmbeddedManifest -Bytes $executableBytes -Label 'Setup.exe' -IdentityName 'MonitorTools.Setup' `
    -ExpectedVersion $assemblyVersion -TemplateRelativePath 'installer\setup.manifest' -RepoRoot $repo
$fileVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo($ExecutablePath).FileVersion
if ($fileVersion -cne $assemblyVersion) { throw "File version '$fileVersion' does not match VERSION ($assemblyVersion)." }
Write-Output "PASS: embedded setup manifest and file version match VERSION ($assemblyVersion)"

# The payload holds runtime files and user documentation only, all of them tracked by git.
Add-Type -AssemblyName System.IO.Compression
$assembly = [Reflection.Assembly]::Load($executableBytes)
$payload = $assembly.GetManifestResourceStream('MonitorTools.Payload.zip')
if ($null -eq $payload) { throw 'Setup.exe has no payload resource.' }
$archive = [IO.Compression.ZipArchive]::new($payload, [IO.Compression.ZipArchiveMode]::Read)
try {
    $entries = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
    $trayBytes = Read-ZipEntryBytes -Archive $archive -EntryName 'app/MonitorTools.exe'
    $workerBytes = Read-ZipEntryBytes -Archive $archive -EntryName 'app/MonitorTools.Worker.exe'
}
finally { $archive.Dispose(); $payload.Dispose() }
foreach ($required in @('Install.ps1', 'Repair.ps1', 'Uninstall.ps1', 'MonitorTools.Common.ps1', 'Switch-MonitorInput.ps1',
        'Detect-Monitors.ps1', 'README.md', 'LICENSE', 'VERSION', 'app/MonitorTools.exe', 'app/MonitorTools.Worker.exe')) {
    if ($entries -notcontains $required) { throw "The payload is missing '$required'." }
}
$forbidden = @($entries | Where-Object { $_ -like 'tests/*' -or $_ -eq 'AGENTS.md' -or $_ -eq 'app/Invoke-TrayCommand.ps1' -or $_ -like '*.cs' -or $_ -like '*.manifest' })
if ($forbidden.Count -gt 0) { throw "The payload ships developer files: $($forbidden -join ', ')" }
Assert-EmbeddedManifest -Bytes $trayBytes -Label 'app/MonitorTools.exe' -IdentityName 'MonitorTools.Tray' `
    -ExpectedVersion $assemblyVersion -TemplateRelativePath 'app\tray.manifest' -RepoRoot $repo
Assert-EmbeddedManifest -Bytes $workerBytes -Label 'app/MonitorTools.Worker.exe' -IdentityName 'MonitorTools.Worker' `
    -ExpectedVersion $assemblyVersion -TemplateRelativePath 'app\worker.manifest' -RepoRoot $repo
Write-Output "PASS: packaged tray and worker executables embed stamped manifests ($assemblyVersion) and Windows 10/11 compatibility"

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

        $tempRepo = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-pkg-git-' + [Guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($tempRepo)
        try {
            foreach ($relativePath in $tracked) {
                $sourceFile = Join-Path $repo ($relativePath.Replace('/', '\'))
                if (-not (Test-Path -LiteralPath $sourceFile -PathType Leaf)) { continue }
                $destinationFile = Join-Path $tempRepo ($relativePath.Replace('/', '\'))
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destinationFile))
                Copy-Item -LiteralPath $sourceFile -Destination $destinationFile -Force
            }
            $initResult = Invoke-CapturedProcess -FilePath $git.Source -Arguments @('-C', $tempRepo, 'init')
            if ($initResult.ExitCode -ne 0) { throw "Temporary git init failed: $($initResult.Output)" }
            $addResult = Invoke-CapturedProcess -FilePath $git.Source -Arguments @('-C', $tempRepo, 'add', '-A')
            if ($addResult.ExitCode -ne 0) { throw "Temporary git add failed: $($addResult.Output)" }
            $commitResult = Invoke-CapturedProcess -FilePath $git.Source -Arguments @(
                '-C', $tempRepo, '-c', 'user.name=Monitor Tools Test', '-c', 'user.email=test@example.invalid',
                'commit', '-m', 'Baseline'
            )
            if ($commitResult.ExitCode -ne 0) { throw "Temporary git commit failed: $($commitResult.Output)" }

            $hostExecutable = (Get-Process -Id $PID).Path
            $tempBuildScript = Join-Path $tempRepo 'Build-Setup.ps1'
            $tempOutExe = Join-Path $tempRepo 'out\Setup.exe'

            $untrackedEngineFile = Join-Path $tempRepo 'engine\UntrackedBroken.cs'
            [IO.File]::WriteAllText($untrackedEngineFile, 'this is invalid C# and must not be compiled;')
            $engineBuild = Invoke-CapturedProcess -FilePath $hostExecutable -Arguments @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tempBuildScript, '-OutputPath', $tempOutExe
            ) -TimeoutSeconds 90
            if ($engineBuild.ExitCode -ne 0) { throw "Build-Setup.ps1 should ignore untracked engine C# files, but failed: $($engineBuild.Output)" }
            if (-not (Test-Path -LiteralPath $tempOutExe -PathType Leaf)) { throw 'Temporary Build-Setup.ps1 did not produce Setup.exe.' }
            if ($engineBuild.Output -notmatch 'UntrackedBroken\.cs') { throw "Build-Setup.ps1 did not warn on untracked engine C# file: $($engineBuild.Output)" }
            Remove-Item -LiteralPath $untrackedEngineFile -Force

            $rmResult = Invoke-CapturedProcess -FilePath $git.Source -Arguments @('-C', $tempRepo, 'rm', '--cached', 'app/Tray.cs')
            if ($rmResult.ExitCode -ne 0) { throw "Temporary git rm failed: $($rmResult.Output)" }
            $trayBuild = Invoke-CapturedProcess -FilePath $hostExecutable -Arguments @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tempBuildScript, '-OutputPath', $tempOutExe
            ) -TimeoutSeconds 90
            if ($trayBuild.ExitCode -eq 0) { throw 'Build-Setup.ps1 unexpectedly succeeded with an untracked app\Tray.cs.' }
            if ($trayBuild.Output -notmatch 'Tray\.cs') { throw "Build-Setup.ps1 failure did not mention untracked app\Tray.cs: $($trayBuild.Output)" }
            Write-Output 'PASS: Build-Setup.ps1 ignores untracked engine/*.cs with warning and rejects untracked app\Tray.cs'
        }
        finally {
            $resolvedTempRepo = [IO.Path]::GetFullPath($tempRepo)
            $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
            if (-not $resolvedTempRepo.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or
                (Split-Path -Leaf $resolvedTempRepo) -notmatch '^monitor-tools-pkg-git-[0-9a-f]{32}$') {
                throw 'Unexpected temporary git repository cleanup path.'
            }
            if ([IO.Directory]::Exists($resolvedTempRepo)) { Remove-Item -LiteralPath $resolvedTempRepo -Recurse -Force }
        }
    }
}
Write-Output "PASS: payload contains $($entries.Count) runtime and documentation files, no tests or contributor files"
