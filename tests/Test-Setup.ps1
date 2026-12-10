param([Parameter(Mandatory = $true)][string]$RepoRoot)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not ('MockDdcCiForTests' -as [type])) {
    Add-Type -Path (Join-Path $RepoRoot 'tests\MockDdcCi.cs')
}
if (-not (Get-Command Assert-Equal -ErrorAction SilentlyContinue)) {
    function Assert-Equal {
        param($Actual, $Expected, [string]$Message)
        if ($Actual -cne $Expected) {
            throw "$Message -- expected '$Expected', received '$Actual'."
        }
    }
}
if (-not (Get-Command Assert-Throws -ErrorAction SilentlyContinue)) {
    function Assert-Throws {
        param([scriptblock]$Action, [string]$Pattern)
        try { & $Action | Out-Null }
        catch {
            if ($_.Exception.Message -notlike $Pattern) { throw }
            return
        }
        throw "Expected an error matching '$Pattern'."
    }
}
if (-not (Get-Command Assert-HandlesReleased -ErrorAction SilentlyContinue)) {
    function Assert-HandlesReleased {
        Assert-Equal ([MockDdcCiForTests]::Released -join ',') `
            ([MockDdcCiForTests]::Acquired -join ',') 'Every acquired handle must be released exactly once'
    }
}

# Installer prompts resolve to this function. Without a plan every prompt is a test failure.
$promptPlan = $null
$promptLog = New-Object System.Collections.Generic.List[string]
function Read-Host {
    param([string]$Prompt)
    if ($null -eq $promptPlan) { throw "Unattended setup attempted to prompt: $Prompt" }
    foreach ($key in @($promptPlan.Keys)) {
        if ($Prompt -like "*$key*") { $promptLog.Add($Prompt); return [string]$promptPlan[$key] }
    }
    throw "Unexpected setup prompt: $Prompt"
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-install-' + [Guid]::NewGuid().ToString('N'))
$sourceRoot = Join-Path $testRoot 'Source Files'
$installedRoot = Join-Path $testRoot 'Installed App'
$dataRoot = "$installedRoot.data"
$hotkeyRoot = Join-Path $testRoot 'Hotkey App'
$hostExecutable = (Get-Process -Id $PID).Path
$trayLog = Join-Path $testRoot 'tray-starts.log'
$previousTrayLog = $env:MONITOR_TOOLS_STANDIN_LOG
[void][IO.Directory]::CreateDirectory($sourceRoot)
[void][IO.Directory]::CreateDirectory((Join-Path $sourceRoot 'app'))
[IO.File]::WriteAllBytes((Join-Path $sourceRoot 'Setup.exe'), [byte[]](1, 2, 3))
[IO.File]::WriteAllBytes((Join-Path $sourceRoot 'app\MonitorTools.Worker.exe'), [byte[]](7, 8, 9))
. (Join-Path $RepoRoot 'MonitorTools.Common.ps1')

function Get-InstalledConfig {
    param([string]$Root)
    return (Get-Content -LiteralPath (Join-Path "$Root.data" 'monitor-profiles.json') -Raw | ConvertFrom-Json)
}

function Get-HotkeyText {
    param($Config)
    $property = $Config.PSObject.Properties['hotkeys']
    if ($null -eq $property) { return '<none>' }
    $pairs = @($property.Value.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" })
    if ($pairs.Count -eq 0) { return '<empty>' }
    return ($pairs -join ';')
}

function New-TestConfig {
    param([string]$Name, [string]$Json)
    $path = Join-Path $testRoot $Name
    [IO.File]::WriteAllText($path, $Json)
    return $path
}

function Get-DeploymentLeftovers {
    param([string]$Root)
    $prefix = '.' + (Split-Path -Leaf $Root) + '.'
    return @(Get-ChildItem -LiteralPath (Split-Path -Parent $Root) -Directory -Force |
        Where-Object { $_.Name.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
}

function Get-TextSha256 {
    param([string]$Text)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}

function Get-FileSha256 {
    param([string]$Path)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}

function Wait-TrayStart {
    param([int]$Count)
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    while ([DateTime]::UtcNow -lt $deadline) {
        try {
            if ([IO.File]::Exists($trayLog)) {
                $lines = @([IO.File]::ReadAllLines($trayLog) | Where-Object { $_ })
                if ($lines.Count -ge $Count) {
                    $parts = $lines[$Count - 1].Split('|')
                    return [pscustomobject]@{ Id = [int]$parts[0]; Path = $parts[1] }
                }
            }
        }
        catch [IO.IOException] { }
        Start-Sleep -Milliseconds 100
    }
    throw "Tray stand-in start $Count was not recorded."
}

function Get-TrayStartCount {
    if (-not [IO.File]::Exists($trayLog)) { return 0 }
    return @([IO.File]::ReadAllLines($trayLog) | Where-Object { $_ }).Count
}

function Use-ThaiCulture {
    # th-TH formats years with the Buddhist calendar unless a format call pins the invariant culture.
    param([scriptblock]$Action)
    $previous = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('th-TH')
        if ([DateTime]::UtcNow.ToString('yyyy') -eq [DateTime]::UtcNow.ToString('yyyy', [Globalization.CultureInfo]::InvariantCulture)) { throw 'The th-TH culture did not take effect.' }
        & $Action
    }
    finally { [Threading.Thread]::CurrentThread.CurrentCulture = $previous }
}

function New-OwnedSibling {
    # A stage or rollback folder beside an installation, optionally with a manifest naming an owner.
    param([string]$Root, [string]$Kind, $Owner)
    $folder = Join-Path (Split-Path -Parent $Root) ('.' + (Split-Path -Leaf $Root) + '.' + $Kind + '-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($folder)
    [IO.File]::WriteAllText((Join-Path $folder 'VERSION'), '0.0.1')
    if ($null -ne $Owner) {
        [IO.File]::WriteAllText((Join-Path $folder 'install-manifest.json'), ([ordered]@{ product = 'Monitor Tools'; installDirectory = $Owner; installedAtUtc = '2001-01-01T00:00:00.0000000Z'; files = @() } | ConvertTo-Json))
    }
    return $folder
}

function Test-ProcessAlive {
    param([int]$Id)
    $process = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $false }
    try { return -not $process.HasExited } finally { $process.Dispose() }
}

try {
    foreach ($name in @(
            'Install.ps1', 'Setup.cmd', 'Run-Profile.ps1', 'Switch-MonitorInput.ps1',
            'Install-ProfileHotkeys.ps1', 'Repair.ps1', 'Uninstall.ps1', 'MonitorTools.Common.ps1',
            'VERSION', 'This-PC.cmd', 'Other-PC.cmd', 'Switch-To-This-PC.cmd',
            'Switch-To-Other-PC.cmd', 'README.md')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $name) -Destination (Join-Path $sourceRoot $name)
    }
    $rawSwitchSource = Get-Content -LiteralPath (Join-Path $sourceRoot 'Switch-MonitorInput.ps1') -Raw
    if (-not $rawSwitchSource.Contains('public static class DdcCiNativeV3') -or -not $rawSwitchSource.Contains('public static class MonitorIdentityNativeV1')) {
        throw 'Mock injection markers changed; refusing to run setup tests.'
    }
    $mockSource = $rawSwitchSource.
        Replace('DdcCiNativeV3', 'MockDdcCiForTests').
        Replace('MonitorIdentityNativeV1', 'MockMonitorIdentityForTests')
    if ($mockSource.Contains('DdcCiNativeV3') -or $mockSource.Contains('MonitorIdentityNativeV1')) { throw 'Mock injection was incomplete; refusing to run setup tests.' }
    [IO.File]::WriteAllText((Join-Path $sourceRoot 'Switch-MonitorInput.ps1'), $mockSource)
    @'
param([switch]$Uninstall)
if (-not $Uninstall) { Set-Content -LiteralPath (Join-Path $PSScriptRoot 'hotkeys-requested.txt') -Value 'requested' }
'@ | Set-Content -LiteralPath (Join-Path $sourceRoot 'Install-ProfileHotkeys.ps1')

    # A stand-in tray: it records each start and exits by itself. It only ever runs from this
    # temporary tree, and shutdown matches the exact path, so a real Monitor Tools tray is untouched.
    $compiler = @(
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($null -eq $compiler) { throw 'The Windows .NET Framework compiler was not found.' }
    $standInSource = Join-Path $testRoot 'TrayStandIn.cs'
    [IO.File]::WriteAllText($standInSource, @'
using System;
using System.IO;
using System.Threading;
internal static class TrayStandIn
{
    private static int Main()
    {
        string log = Environment.GetEnvironmentVariable("MONITOR_TOOLS_STANDIN_LOG");
        string entry = System.Diagnostics.Process.GetCurrentProcess().Id + "|" + System.Reflection.Assembly.GetExecutingAssembly().Location + Environment.NewLine;
        for (int attempt = 0; attempt < 100 && !String.IsNullOrEmpty(log); attempt++)
        {
            try { File.AppendAllText(log, entry); break; } catch (IOException) { Thread.Sleep(20); }
        }
        Thread.Sleep(60000);
        return 0;
    }
}
'@)
    & $compiler /nologo /target:winexe /optimize+ "/out:$(Join-Path $sourceRoot 'app\MonitorTools.exe')" $standInSource | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Tray stand-in compilation failed.' }
    $env:MONITOR_TOOLS_STANDIN_LOG = $trayLog

    $setup = Join-Path $sourceRoot 'Install.ps1'
    $richConfiguration = Join-Path $testRoot 'rich-configuration.json'
    $rich = Get-Content -LiteralPath (Join-Path $RepoRoot 'examples\two-monitors.json') -Raw | ConvertFrom-Json
    $rich | Add-Member -NotePropertyName schemaVersion -NotePropertyValue 2
    $rich | Add-Member -NotePropertyName settings -NotePropertyValue ([pscustomobject]@{ theme = 'system' })
    $rich | Add-Member -NotePropertyName hotkeys -NotePropertyValue ([pscustomobject]@{
        'this-pc' = 'Ctrl+Shift+F11'; diagnostics = 'Ctrl+Shift+F12'
    })
    [IO.File]::WriteAllText($richConfiguration, ($rich | ConvertTo-Json -Depth 10))
    [MockDdcCiForTests]::Reset(2)
    [MockMonitorIdentityForTests]::DuplicateIdentity = $false
    & $setup -Unattended -ConfigurationFile $richConfiguration `
        -InstallDirectory $installedRoot -EnableHotkeys -SkipRegistration | Out-Null
    $installedConfig = Join-Path $dataRoot 'monitor-profiles.json'
    $originalConfig = Get-Content -LiteralPath $installedConfig -Raw
    Assert-Equal (Test-Path -LiteralPath (Join-Path $installedRoot 'hotkeys-requested.txt')) $false 'Isolated setup creates no shortcuts'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $installedRoot 'Run-Profile.ps1')) $true 'Setup copies runtime files'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $installedRoot 'app\MonitorTools.Worker.exe')) $true 'Setup copies the compiled control worker'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $installedRoot 'install-manifest.json')) $true 'Setup writes repair manifest'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $installedRoot 'config-path.txt')).Trim()) $installedConfig 'Setup writes config pointer'
    Assert-Equal (($originalConfig | ConvertFrom-Json).schemaVersion) 2 'Legacy configuration migrates to schema 2'
    $installedObject = $originalConfig | ConvertFrom-Json
    Assert-Equal $installedObject.settings.theme 'system' 'Schema 2 settings survive installation'
    Assert-Equal $installedObject.hotkeys.'this-pc' 'Ctrl+Shift+F11' 'Custom hotkeys are preserved'
    Assert-Equal ($null -eq $installedObject.hotkeys.PSObject.Properties['other-pc']) $true 'An existing hotkey set is never added to'
    Assert-Equal $installedObject.hotkeys.diagnostics 'Ctrl+Shift+F12' 'Additional hotkeys are preserved'
    Assert-Equal ([MockDdcCiForTests]::Writes.Count) 0 'Installation never switches inputs'
    Assert-Equal (Get-TrayStartCount) 0 'A tray that was not running is not started by setup'
    Assert-HandlesReleased

    # A second move failure restores the old app before configuration changes.
    $priorVersion = [IO.File]::ReadAllText((Join-Path $installedRoot 'VERSION'))
    [IO.File]::WriteAllText((Join-Path $sourceRoot 'VERSION'), '2.0.1')
    [MockDdcCiForTests]::Reset(1)
    Assert-Throws {
        & $setup -Unattended -ConfigurationFile (Join-Path $RepoRoot 'examples\one-monitor.json') `
            -InstallDirectory $installedRoot -SkipRegistration -TestFailureBeforeActivation
    } '*Injected failure before application activation*'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $installedRoot 'VERSION'))) $priorVersion 'Move failure restores prior app'
    Assert-Equal (Get-Content -LiteralPath $installedConfig -Raw) $originalConfig 'Move failure preserves prior configuration'
    Assert-Equal @(Get-DeploymentLeftovers $installedRoot).Count 0 'A rolled-back installation leaves no staging folders'
    [IO.File]::WriteAllText((Join-Path $sourceRoot 'VERSION'), $priorVersion)
    Assert-HandlesReleased

    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile (Join-Path $RepoRoot 'examples\one-monitor.json') `
        -InstallDirectory $installedRoot -SkipRegistration | Out-Null
    $backups = @(Get-ChildItem -LiteralPath $dataRoot -Filter '*.bak')
    Assert-Equal $backups.Count 1 'Replacing profiles creates one data backup'
    Assert-Equal (Get-Content -LiteralPath $backups[0].FullName -Raw) $originalConfig 'Backup retains original profile bytes'
    $updatedConfig = Get-Content -LiteralPath $installedConfig -Raw
    Assert-Equal (($updatedConfig | ConvertFrom-Json).profiles.'this-pc'.center) 'displayport1' 'Replacement configuration is installed'
    Assert-Equal ([MockDdcCiForTests]::Writes.Count) 0 'Upgrade never switches inputs'
    Assert-HandlesReleased

    [MockDdcCiForTests]::Reset(1)
    Assert-Throws {
        & $setup -Unattended -ConfigurationFile (Join-Path $RepoRoot 'examples\two-monitors.json') `
            -InstallDirectory $installedRoot -SkipRegistration
    } '*Profile preview failed*'
    Assert-Equal (Get-Content -LiteralPath $installedConfig -Raw) $updatedConfig 'Invalid assignments preserve installed profiles'
    Assert-Equal @(Get-ChildItem -LiteralPath $dataRoot -Filter '*.bak').Count 1 'Validation failure creates no new backups'
    Assert-HandlesReleased

    # Repair-style in-place setup follows the absolute configuration pointer.
    [MockDdcCiForTests]::Reset(1)
    & (Join-Path $installedRoot 'Install.ps1') -Unattended -InstallDirectory $installedRoot `
        -PreserveRegistration -SkipRegistration | Out-Null
    Assert-Equal (Get-Content -LiteralPath $installedConfig -Raw) $updatedConfig 'In-place setup preserves separate configuration'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $installedRoot 'monitor-profiles.json')) $false 'Configuration does not return to app directory'
    Assert-HandlesReleased

    # Repair verification never changes external state.
    & (Join-Path $installedRoot 'Repair.ps1') -VerifyOnly -Quiet
    Add-Content -LiteralPath (Join-Path $installedRoot 'README.md') -Value 'tampered for repair test'
    Assert-Throws { & (Join-Path $installedRoot 'Repair.ps1') -VerifyOnly -Quiet } '*failed verification*'
    $repairRecordPath = Join-Path $testRoot 'repair-launch.json'
    & (Join-Path $installedRoot 'Repair.ps1') -Quiet -TestLaunchRecordPath $repairRecordPath
    $repairLaunch = [IO.File]::ReadAllText($repairRecordPath) | ConvertFrom-Json
    Assert-Equal $repairLaunch.WorkerExisted $true 'Repair launches a copied setup worker'
    Assert-Equal $repairLaunch.Arguments ('--repair-target "' + $installedRoot + '"') 'Repair worker receives explicit install target'
    Assert-Equal (Test-Path -LiteralPath (Split-Path -Parent $repairLaunch.FilePath)) $false 'Repair worker directory is cleaned'

    # WhatIf exercises uninstall targeting without touching files, shortcuts, or registry.
    $backupCountBeforePreview = @(Get-ChildItem -LiteralPath $dataRoot -Filter '*.bak').Count
    & (Join-Path $installedRoot 'Uninstall.ps1') -RemoveConfiguration -SkipRegistration -Quiet -WhatIf
    Assert-Equal (Test-Path -LiteralPath $installedRoot) $true 'Uninstall preview preserves application'
    Assert-Equal (Test-Path -LiteralPath $installedConfig) $true 'Uninstall preview preserves configuration'
    Assert-Equal @(Get-ChildItem -LiteralPath $dataRoot -Filter '*.bak').Count $backupCountBeforePreview 'Uninstall preview preserves backups'
    $manifestPath = Join-Path $installedRoot 'install-manifest.json'
    $manifestText = [IO.File]::ReadAllText($manifestPath)
    $wrongManifest = $manifestText | ConvertFrom-Json
    $wrongManifest.installDirectory = $testRoot
    [IO.File]::WriteAllText($manifestPath, ($wrongManifest | ConvertTo-Json -Depth 10))
    Assert-Throws { & (Join-Path $installedRoot 'Uninstall.ps1') -SkipRegistration -Quiet -WhatIf } '*manifest does not own*'
    [IO.File]::WriteAllText($manifestPath, $manifestText)

    # A pre-2.0 installation migrates its in-app JSON to the separate data directory.
    $legacyRoot = Join-Path $testRoot 'Legacy App'
    [void][IO.Directory]::CreateDirectory($legacyRoot)
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'Install.ps1') -Destination $legacyRoot
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'Switch-MonitorInput.ps1') -Destination $legacyRoot
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'examples\one-monitor.json') -Destination (Join-Path $legacyRoot 'monitor-profiles.json')
    [MockDdcCiForTests]::Reset(1)
    Use-ThaiCulture { & $setup -Unattended -InstallDirectory $legacyRoot -SkipRegistration | Out-Null }
    $migratedPath = Join-Path ($legacyRoot + '.data') 'monitor-profiles.json'
    Assert-Equal (Test-Path -LiteralPath $migratedPath) $true 'Legacy configuration migrates outside the app directory'
    $legacyBackups = @(Get-ChildItem -LiteralPath ($legacyRoot + '.data') -Filter '*.legacy-*.bak')
    Assert-Equal $legacyBackups.Count 1 'Legacy migration retains an explicit backup'
    $gregorianYear = [DateTime]::UtcNow.ToString('yyyy', [Globalization.CultureInfo]::InvariantCulture)
    Assert-Equal ($legacyBackups[0].Name -match ('\.legacy-' + $gregorianYear + '\d{4}-\d{6}\.bak$')) $true "The migration backup name uses the invariant calendar: $($legacyBackups[0].Name)"
    Assert-HandlesReleased
    [IO.File]::WriteAllText((Join-Path $legacyRoot 'user-note.txt'), 'preserve me')
    $legacyDataBefore = @(Get-ChildItem -LiteralPath ($legacyRoot + '.data') -Force | ForEach-Object Name | Sort-Object) -join '|'
    & (Join-Path $legacyRoot 'Uninstall.ps1') -SkipRegistration -Quiet
    Assert-Equal (Test-Path -LiteralPath (Join-Path $legacyRoot 'user-note.txt')) $true 'Uninstall preserves unowned files'
    Assert-Equal (Test-Path -LiteralPath $migratedPath) $true 'Uninstall retains configuration by default'
    Assert-Equal (@(Get-ChildItem -LiteralPath ($legacyRoot + '.data') -Force | ForEach-Object Name | Sort-Object) -join '|') $legacyDataBefore 'Uninstall without RemoveConfiguration leaves the data directory untouched'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $legacyRoot 'Switch-MonitorInput.ps1')) $false 'Uninstall removes manifest-owned files'
    Write-Output 'PASS: staged setup, separate configuration, upgrades, backups, migration, and repair verification'

    # Hotkeys: defaults only when none exist, existing sets preserved, explicit choices honored.
    $plainJson = '"profiles":{"this-pc":{"center":"displayport1"},"other-pc":{"center":"hdmi1"}}'
    $plain = New-TestConfig 'plain.json' ('{' + $plainJson + '}')
    $custom = New-TestConfig 'custom-hotkeys.json' ('{"schemaVersion":2,' + $plainJson + ',"hotkeys":{"focus":"Ctrl+Alt+7"}}')
    $emptyHotkeys = New-TestConfig 'empty-hotkeys.json' ('{"schemaVersion":2,' + $plainJson + ',"hotkeys":{}}')
    $invokeCase = {
        param([hashtable]$Arguments)
        [MockDdcCiForTests]::Reset(1)
        $output = & $setup -InstallDirectory $hotkeyRoot -SkipRegistration @Arguments *>&1 | Out-String -Width 4096
        Assert-HandlesReleased
        Assert-Equal ([MockDdcCiForTests]::Writes.Count) 0 'Setup never switches inputs'
        return $output
    }
    [void](& $invokeCase @{ Unattended = $true; ConfigurationFile = $plain; EnableHotkeys = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'this-pc=Ctrl+Alt+1;other-pc=Ctrl+Alt+2' 'Enabling hotkeys with none saved adds the defaults'
    [void](& $invokeCase @{ Unattended = $true; ConfigurationFile = $custom; EnableHotkeys = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'focus=Ctrl+Alt+7' 'Enabling hotkeys never adds to an existing set'
    [void](& $invokeCase @{ Unattended = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'focus=Ctrl+Alt+7' 'Unattended upgrade keeps existing hotkeys'
    [void](& $invokeCase @{ Unattended = $true; EnableHotkeys = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'focus=Ctrl+Alt+7' 'Unattended enable keeps an existing set unchanged'
    [void](& $invokeCase @{ Unattended = $true; PreserveRegistration = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'focus=Ctrl+Alt+7' 'Repair keeps hotkeys without re-adding defaults'

    $promptPlan = [ordered]@{ 'Keep these profiles' = ''; 'Keep the existing hotkeys' = ''; 'Start Monitor Tools automatically' = 'n'; 'Install with these settings' = '' }
    $promptLog.Clear()
    [void](& $invokeCase @{})
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'focus=Ctrl+Alt+7' 'Interactive upgrade keeps hotkeys by default'
    Assert-Equal (@($promptLog | Where-Object { $_.Contains('Keep the existing hotkeys (focus=Ctrl+Alt+7)?') -and $_.Contains('[Y/n]') }).Count) 1 'Interactive upgrade asks to keep hotkeys, defaulting to yes'
    Assert-Equal (@($promptLog | Where-Object { $_ -like '*Enable Ctrl+Alt+1*' }).Count) 0 'Interactive upgrade does not offer defaults when hotkeys exist'
    $promptPlan['Keep the existing hotkeys'] = 'n'
    [void](& $invokeCase @{})
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) '<none>' 'Declining existing hotkeys removes them'
    $promptPlan = [ordered]@{ 'Keep these profiles' = ''; 'Enable Ctrl+Alt+1' = ''; 'Start Monitor Tools automatically' = 'n'; 'Install with these settings' = '' }
    $promptLog.Clear()
    [void](& $invokeCase @{})
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) '<none>' 'Interactive setup without hotkeys keeps them off by default'
    Assert-Equal (@($promptLog | Where-Object { $_.Contains('Enable Ctrl+Alt+1') -and $_.Contains('[y/N]') }).Count) 1 'Interactive setup offers the defaults, defaulting to no'
    $promptPlan = $null
    $twoHotkeys = New-TestConfig 'two-hotkeys.json' ('{"schemaVersion":2,"profiles":{"this-pc":{"center":"displayport1"},"other-pc":{"center":"hdmi1"},"focus":{"center":"hdmi2"}},"hotkeys":{"this-pc":"Ctrl+Alt+5","focus":"Ctrl+Alt+7"}}')
    [void](& $invokeCase @{ Unattended = $true; ConfigurationFile = $twoHotkeys; EnableHotkeys = $true })
    $promptPlan = [ordered]@{ 'Keep these profiles' = 'n'; 'Input connected to THIS computer' = '1'; 'Input connected to the OTHER computer' = '2'
        'Keep the existing hotkeys' = ''; 'Start Monitor Tools automatically' = 'n'; 'Install with these settings' = '' }
    $promptLog.Clear()
    [void](& $invokeCase @{})
    Assert-Equal (@($promptLog | Where-Object { $_.Contains('Keep the existing hotkeys (this-pc=Ctrl+Alt+5)?') }).Count) 1 'New profiles still offer the saved hotkeys whose profile remains'
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'this-pc=Ctrl+Alt+5' 'Kept hotkeys are copied for profiles that still exist'
    [void](& $invokeCase @{ Unattended = $true; ConfigurationFile = $twoHotkeys; EnableHotkeys = $true })
    $promptPlan['Keep the existing hotkeys'] = 'n'
    [void](& $invokeCase @{})
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) '<none>' 'Declining the saved hotkeys with new profiles leaves none'
    $promptPlan = $null

    $output = & $invokeCase @{ Unattended = $true }
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) '<none>' 'Unattended upgrade does not add hotkeys'
    Assert-Equal ($output -match 'Install hotkeys: False') $true 'Unattended upgrade reports hotkeys off'
    [void](& $invokeCase @{ Unattended = $true; PreserveRegistration = $true; EnableHotkeys = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) '<none>' 'Repair never changes hotkeys'
    [void](& $invokeCase @{ Unattended = $true; EnableHotkeys = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'this-pc=Ctrl+Alt+1;other-pc=Ctrl+Alt+2' 'Unattended enable adds defaults when none exist'
    [void](& $invokeCase @{ Unattended = $true; ConfigurationFile = $emptyHotkeys; EnableHotkeys = $true })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) 'this-pc=Ctrl+Alt+1;other-pc=Ctrl+Alt+2' 'An empty hotkey section counts as none'
    [void](& $invokeCase @{ Unattended = $true; ConfigurationFile = $custom })
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $hotkeyRoot)) '<none>' 'An explicit choice from the setup window to disable hotkeys wins'

    # Sign-in startup: unattended upgrades keep the existing registration unless asked to enable it.
    $ownStartup = '"' + (Join-Path $hotkeyRoot 'app\MonitorTools.exe') + '"'
    $otherStartup = '"' + (Join-Path $testRoot 'Some Other Install\app\MonitorTools.exe') + '"'
    Assert-Equal ((& $invokeCase @{ Unattended = $true; TestStartupCommand = $ownStartup }) -match 'Start at sign-in: True') $true 'Unattended upgrade keeps sign-in startup'
    Assert-Equal ((& $invokeCase @{ Unattended = $true; TestStartupCommand = $otherStartup }) -match 'Start at sign-in: False') $true 'A sign-in entry for another installation is not treated as this one'
    Assert-Equal ((& $invokeCase @{ Unattended = $true; TestStartupCommand = (Join-Path $hotkeyRoot 'app\MonitorTools.exe') }) -match 'Start at sign-in: True') $true 'An unquoted sign-in entry for this installation counts'
    Assert-Equal ((& $invokeCase @{ Unattended = $true }) -match 'Start at sign-in: False') $true 'Unattended upgrade keeps startup off'
    Assert-Equal ((& $invokeCase @{ Unattended = $true; StartAtLogin = $true }) -match 'Start at sign-in: True') $true 'StartAtLogin enables startup'
    Assert-Equal ((& $invokeCase @{ Unattended = $true; ConfigurationFile = $custom; TestStartupCommand = $ownStartup }) -match 'Start at sign-in: False') $true 'The setup window choice to disable startup wins'
    Assert-Equal ((& $invokeCase @{ Unattended = $true; PreserveRegistration = $true; TestStartupCommand = $ownStartup }) -match 'Start at sign-in: True') $true 'Repair keeps sign-in startup'
    Write-Output 'PASS: hotkey and sign-in preservation rules for upgrade, repair, unattended, and interactive setup'

    # A stale setup window: the caller's hash of the profiles it read must still match.
    $hotkeyConfig = Join-Path "$hotkeyRoot.data" 'monitor-profiles.json'
    $hotkeyManifest = Join-Path $hotkeyRoot 'install-manifest.json'
    [void](& $invokeCase @{ Unattended = $true; PreserveRegistration = $true; ExpectedConfigurationHash = (Get-FileSha256 $hotkeyConfig) })
    $expectedBytes = [IO.File]::ReadAllText($hotkeyConfig)
    $manifestBefore = [IO.File]::ReadAllText($hotkeyManifest)
    foreach ($stale in @((Get-TextSha256 'an older profile file'), 'absent')) {
        Assert-Throws { & $invokeCase @{ Unattended = $true; PreserveRegistration = $true; ExpectedConfigurationHash = $stale } } '*Profiles changed while setup was open*'
        Assert-Equal ([IO.File]::ReadAllText($hotkeyConfig)) $expectedBytes 'A changed or newly created profile file is not overwritten'
        Assert-Equal ([IO.File]::ReadAllText($hotkeyManifest)) $manifestBefore 'A stale setup does not replace the application'
        Assert-Equal @(Get-DeploymentLeftovers $hotkeyRoot).Count 0 'A stale setup creates no staging folders'
    }
    $hiddenConfig = "$hotkeyConfig.hidden"
    [IO.File]::Move($hotkeyConfig, $hiddenConfig)
    try {
        Assert-Throws { & $invokeCase @{ Unattended = $true; ConfigurationFile = $plain; ExpectedConfigurationHash = (Get-FileSha256 $hiddenConfig) } } '*Profiles changed while setup was open*'
        Assert-Equal ([IO.File]::Exists($hotkeyConfig)) $false 'A deleted profile file is not recreated by a stale setup'
    }
    finally { [IO.File]::Move($hiddenConfig, $hotkeyConfig) }
    $freshRoot = Join-Path $testRoot 'Fresh App'
    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile $plain -InstallDirectory $freshRoot -SkipRegistration -ExpectedConfigurationHash absent | Out-Null
    Assert-Equal (Test-Path -LiteralPath (Join-Path "$freshRoot.data" 'monitor-profiles.json')) $true 'An expected absent profile file allows a new installation'
    Assert-HandlesReleased
    Write-Output 'PASS: stale setup detection for changed, unchanged, appeared, and disappeared profiles'

    # A saved monitor that is asleep: its settings are kept, previews skip only its stable ID.
    [MockDdcCiForTests]::Reset(3)
    $threeMonitors = @(& (Join-Path $sourceRoot 'Switch-MonitorInput.ps1') -List -PassThru)
    Assert-HandlesReleased
    Assert-Equal $threeMonitors.Count 3 'Fixture inventory has three monitors'
    $idA = [string]$threeMonitors[0].StableId; $idB = [string]$threeMonitors[1].StableId; $idC = [string]$threeMonitors[2].StableId
    Assert-Equal ($idC -match '^id-[0-9a-f]{20}$') $true 'Fixture IDs use the stable ID format'
    $asleepJson = '{"schemaVersion":2,"monitors":{"' + $idC + '":{"label":"Asleep display"}},"profiles":{' +
        '"this-pc":{"' + $idA + '":"displayport1","' + $idB + '":"displayport1","' + $idC + '":{"input":"0x05","brightness":30}},' +
        '"other-pc":{"' + $idA + '":"hdmi1","' + $idB + '":"hdmi1","' + $idC + '":"hdmi1"},' +
        '"asleep-only":{"' + $idC + '":"hdmi2"},"by-position":{"left":"hdmi1","right":"hdmi1"}}}'
    $asleepConfig = New-TestConfig 'asleep.json' $asleepJson
    $asleepRoot = Join-Path $testRoot 'Asleep App'
    [MockDdcCiForTests]::Reset(2)
    $asleepOutput = & $setup -Unattended -ConfigurationFile $asleepConfig -InstallDirectory $asleepRoot -SkipRegistration *>&1 | Out-String -Width 4096
    Assert-HandlesReleased
    Assert-Equal ([MockDdcCiForTests]::Writes.Count) 0 'Previewing never switches inputs'
    Assert-Equal ($asleepOutput -match 'installed\.') $true 'Installation succeeds while a saved monitor is not detected'
    Assert-Equal ([regex]::Matches($asleepOutput, 'Not currently detected').Count) 1 'The missing monitor is reported once'
    Assert-Equal ($asleepOutput.Contains("Asleep display ($idC)")) $true 'The warning names the missing monitor'
    Assert-Equal ($asleepOutput -match "Profile 'asleep-only' has no detected monitors") $true 'A profile with only missing monitors is not previewed'
    $asleepSaved = Get-InstalledConfig $asleepRoot
    foreach ($profileName in @('this-pc', 'other-pc', 'asleep-only')) {
        Assert-Equal ($null -ne $asleepSaved.profiles.$profileName.PSObject.Properties[$idC]) $true "The saved file keeps the missing monitor in $profileName"
    }
    Assert-Equal ([int]$asleepSaved.profiles.'this-pc'.$idC.brightness) 30 'The missing monitor keeps its scene'
    Assert-Equal ($null -ne $asleepSaved.profiles.'by-position'.PSObject.Properties['left']) $true 'Position keys are saved and previewed as written'
    [MockDdcCiForTests]::Reset(2)
    $badPosition = New-TestConfig 'bad-position.json' ('{"profiles":{"this-pc":{"' + $idA + '":"hdmi1","center":"hdmi1"}}}')
    Assert-Throws { & $setup -Unattended -ConfigurationFile $badPosition -InstallDirectory $asleepRoot -SkipRegistration } '*Profile preview failed*'
    Assert-HandlesReleased
    Write-Output 'PASS: installation keeps and skips previewing saved monitors that are not detected'

    # Files a previous release installed but this release dropped are removed; user files are not.
    [IO.File]::WriteAllText((Join-Path $hotkeyRoot 'obsolete-tool.ps1'), 'dropped')
    [void][IO.Directory]::CreateDirectory((Join-Path $hotkeyRoot 'legacy-dir\nested'))
    [IO.File]::WriteAllText((Join-Path $hotkeyRoot 'legacy-dir\nested\old.txt'), 'dropped')
    [IO.File]::WriteAllText((Join-Path $hotkeyRoot 'user-note.txt'), 'keep me')
    $previousManifest = [IO.File]::ReadAllText($hotkeyManifest) | ConvertFrom-Json
    $previousManifest.files = @($previousManifest.files) + @(
        [pscustomobject]@{ path = 'obsolete-tool.ps1'; sha256 = (Get-FileSha256 (Join-Path $hotkeyRoot 'obsolete-tool.ps1')) },
        [pscustomobject]@{ path = 'legacy-dir/nested/old.txt'; sha256 = (Get-FileSha256 (Join-Path $hotkeyRoot 'legacy-dir\nested\old.txt')) })
    [IO.File]::WriteAllText($hotkeyManifest, ($previousManifest | ConvertTo-Json -Depth 5))
    [void](& $invokeCase @{ Unattended = $true; PreserveRegistration = $true })
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyRoot 'obsolete-tool.ps1')) $false 'Upgrade removes a file the new release no longer ships'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyRoot 'legacy-dir')) $false 'Upgrade removes directories left empty'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $hotkeyRoot 'user-note.txt'))) 'keep me' 'Upgrade keeps files the manifest never listed'
    $newManifest = [IO.File]::ReadAllText($hotkeyManifest) | ConvertFrom-Json
    Assert-Equal (@($newManifest.files | Where-Object { $_.path -eq 'obsolete-tool.ps1' }).Count) 0 'The new manifest does not list dropped files'
    & (Join-Path $hotkeyRoot 'Repair.ps1') -VerifyOnly -Quiet
    Write-Output 'PASS: dropped payload files are pruned on upgrade and unlisted files survive'

    # Leftover staging folders from earlier runs are swept; unrelated siblings are not.
    $hotkeyParent = Split-Path -Parent $hotkeyRoot
    $staleStage = Join-Path $hotkeyParent ('.Hotkey App.stage-' + [Guid]::NewGuid().ToString('N'))
    $staleRollback = Join-Path $hotkeyParent ('.Hotkey App.rollback-' + [Guid]::NewGuid().ToString('N'))
    $decoys = @((Join-Path $hotkeyParent '.Hotkey App.stage-keepme'), (Join-Path $hotkeyParent ('.Other App.rollback-' + [Guid]::NewGuid().ToString('N'))))
    foreach ($folder in @($staleStage, $staleRollback) + $decoys) {
        [void][IO.Directory]::CreateDirectory($folder)
        [IO.File]::WriteAllText((Join-Path $folder 'file.txt'), 'leftover')
    }
    [void](& $invokeCase @{ Unattended = $true; PreserveRegistration = $true })
    Assert-Equal (Test-Path -LiteralPath $staleStage) $false 'A stale stage folder is swept'
    Assert-Equal (Test-Path -LiteralPath $staleRollback) $false 'A stale rollback folder is swept once the installation is intact'
    foreach ($decoy in $decoys) {
        Assert-Equal (Test-Path -LiteralPath $decoy) $true "An unrelated sibling was preserved: $decoy"
        Remove-Item -LiteralPath $decoy -Recurse -Force
    }
    $foreignSiblings = @(
        (New-OwnedSibling -Root $hotkeyRoot -Kind rollback -Owner ''),
        (New-OwnedSibling -Root $hotkeyRoot -Kind rollback -Owner 'C:\bad<>|path'),
        (New-OwnedSibling -Root $hotkeyRoot -Kind rollback -Owner (Join-Path $testRoot 'Another App')),
        (New-OwnedSibling -Root $hotkeyRoot -Kind stage -Owner (Join-Path $testRoot 'Another App')))
    [IO.File]::WriteAllText((Join-Path (New-OwnedSibling -Root $hotkeyRoot -Kind rollback -Owner $null) 'install-manifest.json'), '{ not json')
    $foreignSiblings += @(Get-DeploymentLeftovers $hotkeyRoot | Where-Object { $foreignSiblings -notcontains $_.FullName } | ForEach-Object FullName)
    $foreignOutput = & $invokeCase @{ Unattended = $true; PreserveRegistration = $true }
    Assert-Equal ($foreignOutput -match 'installed\.') $true 'Invalid or foreign rollback manifests do not abort setup'
    Assert-Equal ([regex]::Matches($foreignOutput, 'do not belong to').Count) 1 'Folders that are not ours are reported once'
    foreach ($foreign in $foreignSiblings) { Assert-Equal (Test-Path -LiteralPath $foreign) $true "A folder that is not ours was kept: $foreign" }
    $foreignRoot = Join-Path $testRoot 'Foreign App'
    $foreignForMissing = @((New-OwnedSibling -Root $foreignRoot -Kind rollback -Owner ''), (New-OwnedSibling -Root $foreignRoot -Kind rollback -Owner (Join-Path $testRoot 'Another App')))
    [MockDdcCiForTests]::Reset(1)
    $foreignInstall = & $setup -Unattended -ConfigurationFile $plain -InstallDirectory $foreignRoot -SkipRegistration *>&1 | Out-String -Width 4096
    Assert-HandlesReleased
    Assert-Equal ($foreignInstall -match 'Restored the previous installation') $false 'A rollback that is not ours is never restored'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $foreignRoot 'VERSION'))) ([IO.File]::ReadAllText((Join-Path $sourceRoot 'VERSION'))) 'A fresh installation proceeds beside foreign rollbacks'
    foreach ($foreign in $foreignForMissing + $foreignSiblings) { Remove-Item -LiteralPath $foreign -Recurse -Force }

    # Setup killed between its two moves: the next run restores the newest previous installation.
    $versionBeforeInterrupt = [IO.File]::ReadAllText((Join-Path $hotkeyRoot 'VERSION'))
    $configBeforeInterrupt = [IO.File]::ReadAllText($hotkeyConfig)
    & $hostExecutable -NoProfile -ExecutionPolicy Bypass -File $setup -Unattended -InstallDirectory $hotkeyRoot `
        -PreserveRegistration -SkipRegistration -TestInterruptBetweenMoves *> $null
    Assert-Equal $LASTEXITCODE 3 'The interrupted setup stopped between moves'
    Assert-Equal (Test-Path -LiteralPath $hotkeyRoot) $false 'The interruption left no application directory'
    $interruptedRollbacks = @(Get-DeploymentLeftovers $hotkeyRoot | Where-Object { $_.Name -like '*.rollback-*' })
    Assert-Equal $interruptedRollbacks.Count 1 'The interruption left the previous installation in a rollback folder'
    $olderRollback = Join-Path $hotkeyParent ('.Hotkey App.rollback-' + [Guid]::NewGuid().ToString('N'))
    Copy-Item -LiteralPath $interruptedRollbacks[0].FullName -Destination $olderRollback -Recurse
    $olderManifest = [IO.File]::ReadAllText((Join-Path $olderRollback 'install-manifest.json')) | ConvertFrom-Json
    $olderManifest.installedAtUtc = '2000-01-01T00:00:00.0000000Z'
    [IO.File]::WriteAllText((Join-Path $olderRollback 'install-manifest.json'), ($olderManifest | ConvertTo-Json -Depth 5))
    [IO.File]::WriteAllText((Join-Path $olderRollback 'VERSION'), '0.0.1')
    $recoveryOutput = & $invokeCase @{ Unattended = $true; PreserveRegistration = $true }
    Assert-Equal ($recoveryOutput -match 'Restored the previous installation') $true 'Recovery is reported'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $hotkeyRoot 'VERSION'))) $versionBeforeInterrupt 'The newest previous installation is restored and upgraded'
    Assert-Equal ([IO.File]::ReadAllText($hotkeyConfig)) $configBeforeInterrupt 'Recovery keeps the profiles'
    Assert-Equal @(Get-DeploymentLeftovers $hotkeyRoot).Count 0 'Recovery sweeps the interrupted stage and older rollbacks'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyRoot 'user-note.txt')) $true 'Recovery keeps user files'

    # Final cleanup failures are warnings: the installation itself succeeded.
    $cleanupOutput = & $invokeCase @{ Unattended = $true; PreserveRegistration = $true; TestCleanupFailure = $true }
    Assert-Equal ($cleanupOutput -match 'Injected cleanup failure') $true 'A cleanup failure is reported as a warning'
    Assert-Equal ($cleanupOutput -match 'installed\.') $true 'A cleanup failure does not fail the installation'
    Assert-Equal @(Get-DeploymentLeftovers $hotkeyRoot).Count 1 'The folder that could not be removed remains'
    [void](& $invokeCase @{ Unattended = $true; PreserveRegistration = $true })
    Assert-Equal @(Get-DeploymentLeftovers $hotkeyRoot).Count 0 'The next setup sweeps the leftover folder'
    Write-Output 'PASS: interrupted installation recovery, leftover sweeping, and tolerated cleanup failures'

    # Uninstall -RemoveConfiguration removes the profiles and their backups; other files stay.
    $hotkeyData = "$hotkeyRoot.data"
    [IO.File]::WriteAllText((Join-Path $hotkeyData 'monitor-profiles.json.legacy-20200101-000000.bak'), 'legacy')
    [IO.File]::WriteAllText((Join-Path $hotkeyData 'monitor-profiles.json.manual.bak'), 'hand-made')
    [IO.File]::WriteAllText((Join-Path $hotkeyData 'notes.txt'), 'user notes')
    $stagingFile = Join-Path $hotkeyData ('.profiles-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($stagingFile, 'interrupted save')
    [IO.File]::WriteAllText((Join-Path $hotkeyData '.profiles-notes.tmp'), 'not a staging file')
    $appBackup = Join-Path $hotkeyRoot ('monitor-profiles.json.20200101-000000-' + [Guid]::NewGuid().ToString('N') + '.bak')
    [IO.File]::WriteAllText($appBackup, 'first-release backup')
    $ownedLeftovers = @((New-OwnedSibling -Root $hotkeyRoot -Kind stage -Owner $null), (New-OwnedSibling -Root $hotkeyRoot -Kind rollback -Owner $hotkeyRoot))
    $foreignLeftover = New-OwnedSibling -Root $hotkeyRoot -Kind rollback -Owner (Join-Path $testRoot 'Another App')
    Assert-Equal (@(Get-MonitorToolsConfigBackups -Path $hotkeyConfig).Count -gt 0) $true 'Fixture has timestamped backups'
    $uninstallOutput = & (Join-Path $hotkeyRoot 'Uninstall.ps1') -RemoveConfiguration -SkipRegistration *>&1 | Out-String -Width 4096
    Assert-Equal (Test-Path -LiteralPath $stagingFile) $false 'Uninstall removes interrupted-save staging files'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyData '.profiles-notes.tmp')) $true 'Uninstall keeps files that only resemble staging files'
    Assert-Equal (Test-Path -LiteralPath $appBackup) $false 'Uninstall removes first-release backups in the application folder'
    foreach ($leftover in $ownedLeftovers) { Assert-Equal (Test-Path -LiteralPath $leftover) $false "Uninstall removes owned setup folders: $leftover" }
    Assert-Equal (Test-Path -LiteralPath $foreignLeftover) $true 'Uninstall keeps setup folders that belong elsewhere'
    Remove-Item -LiteralPath $foreignLeftover -Recurse -Force
    Assert-Equal (Test-Path -LiteralPath $hotkeyConfig) $false 'Uninstall removes the profiles'
    Assert-Equal @(Get-MonitorToolsConfigBackups -Path $hotkeyConfig).Count 0 'Uninstall removes timestamped profile backups'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyData 'monitor-profiles.json.legacy-20200101-000000.bak')) $false 'Uninstall removes the migration backup'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyData 'monitor-profiles.json.manual.bak')) $true 'Uninstall keeps hand-named backups'
    Assert-Equal (Test-Path -LiteralPath (Join-Path $hotkeyData 'notes.txt')) $true 'Uninstall keeps other user files'
    Assert-Equal ($uninstallOutput -match 'notes\.txt') $true 'Uninstall reports what remains in the data directory'
    $cleanRoot = Join-Path $testRoot 'Clean App'
    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile $plain -InstallDirectory $cleanRoot -SkipRegistration | Out-Null
    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile $custom -InstallDirectory $cleanRoot -SkipRegistration | Out-Null
    Assert-HandlesReleased
    Assert-Equal @(Get-MonitorToolsConfigBackups -Path (Join-Path "$cleanRoot.data" 'monitor-profiles.json')).Count 1 'Fixture has a backup'
    # A rollback of this very installation must not survive to be "restored" by a later setup.
    $cleanRollback = Join-Path (Split-Path -Parent $cleanRoot) ('.Clean App.rollback-' + [Guid]::NewGuid().ToString('N'))
    Copy-Item -LiteralPath $cleanRoot -Destination $cleanRollback -Recurse
    & (Join-Path $cleanRoot 'Uninstall.ps1') -RemoveConfiguration -SkipRegistration -Quiet
    Assert-Equal (Test-Path -LiteralPath "$cleanRoot.data") $false 'Uninstall removes an emptied data directory'
    Assert-Equal (Test-Path -LiteralPath $cleanRoot) $false 'Uninstall removes the application directory'
    Assert-Equal (Test-Path -LiteralPath $cleanRollback) $false 'Uninstall removes the rollback of the uninstalled version'
    [MockDdcCiForTests]::Reset(1)
    $afterUninstall = & $setup -Unattended -ConfigurationFile $plain -InstallDirectory $cleanRoot -SkipRegistration *>&1 | Out-String -Width 4096
    Assert-HandlesReleased
    Assert-Equal ($afterUninstall -match 'Restored the previous installation') $false 'A setup after uninstall starts fresh'
    Assert-Equal (Get-HotkeyText (Get-InstalledConfig $cleanRoot)) '<none>' 'A setup after uninstall does not bring back removed profiles'
    Write-Output 'PASS: uninstall configuration removal includes backups and preserves other files'

    # Running tray: checks that can fail run before it is stopped; failures and upgrades restart it.
    Start-MonitorToolsTray -Root $installedRoot -Confirm:$false
    $firstTray = Wait-TrayStart 1
    Assert-Equal $firstTray.Path (Join-Path $installedRoot 'app\MonitorTools.exe') 'The stand-in tray runs from the installation'
    $raceSetup = Join-Path $sourceRoot 'Install-Race.ps1'
    $setupSource = [IO.File]::ReadAllText($setup)
    $marker = '    # Serialize deployment with editor/script saves and reject choices based on stale profiles.'
    Assert-Equal ($setupSource.Contains($marker)) $true 'Concurrency injection marker must exist'
    $concurrentJson = '{"schemaVersion":2,"profiles":{"this-pc":{"center":"0x05"}}}'
    $injectedSave = '    [IO.File]::WriteAllText($configPath, ''' + $concurrentJson + ''')'
    [IO.File]::WriteAllText($raceSetup, $setupSource.Replace($marker, ($injectedSave + [Environment]::NewLine + $marker)))
    $versionBeforeRace = [IO.File]::ReadAllText((Join-Path $installedRoot 'VERSION'))
    # Simulate an editor save after setup read the old profiles, before activation.
    Assert-Throws {
        & $raceSetup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration
    } '*Profiles changed while setup was open*'
    Assert-Equal ([IO.File]::ReadAllText($installedConfig)) $concurrentJson 'A concurrent profile save survives aborted deployment and rollback'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $installedRoot 'VERSION'))) $versionBeforeRace 'Concurrent edit prevents application activation'
    Assert-Equal (Test-ProcessAlive $firstTray.Id) $true 'A rejected installation does not stop the running tray'
    Assert-Equal (Get-TrayStartCount) 1 'A rejected installation does not restart the tray'

    Assert-Throws {
        & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration -TestFailureBeforeActivation -TestElevation NotElevated
    } '*Injected failure before application activation*'
    $secondTray = Wait-TrayStart 2
    Assert-Equal (Test-ProcessAlive $firstTray.Id) $false 'Deployment stops the running tray'
    Assert-Equal $secondTray.Path (Join-Path $installedRoot 'app\MonitorTools.exe') 'A failed installation restarts the restored tray'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $installedRoot 'VERSION'))) $versionBeforeRace 'The failed installation was rolled back'

    & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration -TestElevation NotElevated | Out-Null
    $thirdTray = Wait-TrayStart 3
    Assert-Equal (Test-ProcessAlive $secondTray.Id) $false 'Upgrade stops the restored tray'
    Assert-Equal $thirdTray.Path (Join-Path $installedRoot 'app\MonitorTools.exe') 'A successful upgrade restarts the tray'
    Stop-MonitorToolsProcesses -Root $installedRoot -Confirm:$false
    Assert-Equal (Test-ProcessAlive $thirdTray.Id) $false 'The stand-in tray stopped'
    & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration | Out-Null
    Start-Sleep -Milliseconds 1500
    Assert-Equal (Get-TrayStartCount) 3 'Setup does not start a tray that was not running'

    # An elevated setup never starts the tray (it would run elevated).
    Start-MonitorToolsTray -Root $installedRoot -Confirm:$false
    $fourthTray = Wait-TrayStart 4
    $elevatedOutput = & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration -TestElevation Elevated *>&1 | Out-String -Width 4096
    Start-Sleep -Milliseconds 1500
    Assert-Equal (Test-ProcessAlive $fourthTray.Id) $false 'An elevated setup still stops the tray'
    Assert-Equal (Get-TrayStartCount) 4 'An elevated setup does not restart the tray'
    Assert-Equal ($elevatedOutput -match 'running as administrator') $true 'The user is told to start Monitor Tools from the Start menu'

    # A failed rollback: no restart from a half-removed installation, and its rollback is kept until
    # the installation verifies again.
    Start-MonitorToolsTray -Root $installedRoot -Confirm:$false
    $fifthTray = Wait-TrayStart 5
    $rollbackPreserved = $null
    try { & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration -TestFailureAfterActivation -TestRollbackFailure -TestElevation NotElevated *> $null }
    catch { $rollbackPreserved = $_.Exception.Message }
    Assert-Equal ($rollbackPreserved -like '*Rollback is preserved*') $true "A failed rollback is reported: $rollbackPreserved"
    Start-Sleep -Milliseconds 1500
    Assert-Equal (Test-ProcessAlive $fifthTray.Id) $false 'The failed installation stopped the tray'
    Assert-Equal (Get-TrayStartCount) 5 'The tray is not started from a half-removed installation'
    $preservedRollbacks = @(Get-DeploymentLeftovers $installedRoot)
    Assert-Equal $preservedRollbacks.Count 1 'The preserved rollback exists'
    Assert-Equal (Test-MonitorToolsInstallationIntact -Root $installedRoot) $false 'The half-removed installation fails verification'
    $repairOutput = & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration -TestElevation NotElevated *>&1 | Out-String -Width 4096
    Assert-Equal ($repairOutput -match 'were kept because') $true 'An unverified installation keeps its rollback and says so'
    Assert-Equal (Test-Path -LiteralPath $preservedRollbacks[0].FullName) $true 'The preserved rollback survives the next run'
    Assert-Equal (Test-MonitorToolsInstallationIntact -Root $installedRoot) $true 'The next run repairs the installation'
    & $setup -Unattended -InstallDirectory $installedRoot -PreserveRegistration -SkipRegistration -TestElevation NotElevated | Out-Null
    Assert-Equal @(Get-DeploymentLeftovers $installedRoot).Count 0 'Once verified, the old rollback is swept'
    Write-Output 'PASS: tray stays up through rejected installs and restarts only after a clean failure, rollback, or upgrade'

    # H1: Legacy settings.hotkeys migration and removal across Disable, Enable, and top-level precedence.
    $legacyHotkeyRoot = Join-Path $testRoot 'Legacy Hotkeys App'
    $legacyHotkeyConfig = New-TestConfig 'legacy-hotkeys.json' ('{"schemaVersion":2,"profiles":{"this-pc":{"center":"displayport1"},"other-pc":{"center":"hdmi1"}},"settings":{"theme":"dark","hotkeys":{"focus":"Ctrl+Alt+7"}}}')
    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile $legacyHotkeyConfig -InstallDirectory $legacyHotkeyRoot -SkipRegistration | Out-Null
    Assert-HandlesReleased
    $disabledLegacy = Get-InstalledConfig $legacyHotkeyRoot
    Assert-Equal (Get-HotkeyText $disabledLegacy) '<none>' 'Disabling hotkeys removes legacy settings.hotkeys'
    Assert-Equal ($null -eq $disabledLegacy.settings.PSObject.Properties['hotkeys']) $true 'Legacy settings.hotkeys property is removed on Disable'
    Assert-Equal $disabledLegacy.settings.theme 'dark' 'Other settings survive settings.hotkeys removal'
    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile $legacyHotkeyConfig -InstallDirectory $legacyHotkeyRoot -EnableHotkeys -SkipRegistration | Out-Null
    Assert-HandlesReleased
    $enabledLegacy = Get-InstalledConfig $legacyHotkeyRoot
    Assert-Equal (Get-HotkeyText $enabledLegacy) 'focus=Ctrl+Alt+7' 'Legacy settings.hotkeys migrates to top-level hotkeys when absent'
    Assert-Equal ($null -eq $enabledLegacy.settings.PSObject.Properties['hotkeys']) $true 'Legacy settings.hotkeys property is removed on Enable'
    $precedenceConfig = New-TestConfig 'hotkey-precedence.json' ('{"schemaVersion":2,"profiles":{"this-pc":{"center":"displayport1"},"other-pc":{"center":"hdmi1"}},"hotkeys":{},"settings":{"theme":"dark","hotkeys":{"focus":"Ctrl+Alt+7"}}}')
    [MockDdcCiForTests]::Reset(1)
    & $setup -Unattended -ConfigurationFile $precedenceConfig -InstallDirectory $legacyHotkeyRoot -EnableHotkeys -SkipRegistration | Out-Null
    Assert-HandlesReleased
    $precedenceSaved = Get-InstalledConfig $legacyHotkeyRoot
    Assert-Equal (Get-HotkeyText $precedenceSaved) 'this-pc=Ctrl+Alt+1;other-pc=Ctrl+Alt+2' 'Existing empty top-level hotkeys takes precedence over legacy settings.hotkeys'
    Assert-Equal ($null -eq $precedenceSaved.settings.PSObject.Properties['hotkeys']) $true 'Legacy settings.hotkeys is removed even when top-level hotkeys existed'

    # H3: Preview keeps stale stable IDs only when eligible for Find-MonitorBySavedSerial and unbound in monitors.
    [MockDdcCiForTests]::Reset(2)
    $twoMonitors = @(& (Join-Path $sourceRoot 'Switch-MonitorInput.ps1') -List -PassThru)
    Assert-HandlesReleased
    $live1 = $twoMonitors[0]; $live2 = $twoMonitors[1]
    $staleId = 'id-00000000000000000001'
    $serialRoot = Join-Path $testRoot 'Serial Preview App'
    $serialEligibleConfig = New-TestConfig 'serial-eligible.json' (@{
        schemaVersion = 2
        monitors = @{
            ([string]$live1.StableId) = @{ label = 'Left'; identityStatus = [string]$live1.IdentityStatus; model = [string]$live1.Model; serial = [string]$live1.Serial; devicePath = [string]$live1.DevicePath }
            $staleId = @{ label = 'Renamed Display'; identityStatus = 'edid-serial'; model = [string]$live2.Model; serial = [string]$live2.Serial; devicePath = 'mock://display/old' }
        }
        profiles = @{
            'this-pc' = @{ ([string]$live1.StableId) = 'displayport1'; $staleId = 'hdmi1' }
            'other-pc' = @{ ([string]$live1.StableId) = 'hdmi1'; $staleId = 'displayport1' }
        }
    } | ConvertTo-Json -Depth 6)
    [MockDdcCiForTests]::Reset(2)
    $serialOutput = & $setup -Unattended -ConfigurationFile $serialEligibleConfig -InstallDirectory $serialRoot -SkipRegistration *>&1 | Out-String -Width 4096
    Assert-HandlesReleased
    Assert-Equal ($serialOutput -match 'Not currently detected') $false 'Preview retains stale ID eligible for saved-serial fallback without warning'
    $serialSaved = Get-InstalledConfig $serialRoot
    Assert-Equal $serialSaved.profiles.'this-pc'.$staleId 'hdmi1' 'Saved config preserves serial-fallback stale ID'
    $serialBoundConfig = New-TestConfig 'serial-bound.json' (@{
        schemaVersion = 2
        monitors = @{
            ([string]$live1.StableId) = @{ label = 'Left'; identityStatus = [string]$live1.IdentityStatus; model = [string]$live1.Model; serial = [string]$live1.Serial; devicePath = [string]$live1.DevicePath }
            ([string]$live2.StableId) = @{ label = 'Right'; identityStatus = [string]$live2.IdentityStatus; model = [string]$live2.Model; serial = [string]$live2.Serial; devicePath = [string]$live2.DevicePath }
            $staleId = @{ label = 'Old Right'; identityStatus = 'edid-serial'; model = [string]$live2.Model; serial = [string]$live2.Serial; devicePath = 'mock://display/old' }
        }
        profiles = @{
            'this-pc' = @{ ([string]$live1.StableId) = 'displayport1'; ([string]$live2.StableId) = 'displayport1'; $staleId = 'hdmi1' }
            'other-pc' = @{ ([string]$live1.StableId) = 'hdmi1'; ([string]$live2.StableId) = 'hdmi1'; $staleId = 'displayport1' }
        }
    } | ConvertTo-Json -Depth 6)
    [MockDdcCiForTests]::Reset(2)
    $boundOutput = & $setup -Unattended -ConfigurationFile $serialBoundConfig -InstallDirectory $serialRoot -SkipRegistration *>&1 | Out-String -Width 4096
    Assert-HandlesReleased
    Assert-Equal ($boundOutput -match 'Not currently detected' -and $boundOutput.Contains($staleId)) $true 'Preview omits stale ID when live serial match is already bound in monitors'
    $ambiguousSerialConfig = New-TestConfig 'serial-ambiguous.json' (@{
        schemaVersion = 2
        monitors = @{
            $staleId = @{ label = 'Shared Serial'; identityStatus = 'edid-serial'; model = 'Mock Model shared'; serial = 'SERIAL-shared'; devicePath = 'mock://display/old' }
        }
        profiles = @{
            'this-pc' = @{ $staleId = 'hdmi1' }
            'other-pc' = @{ $staleId = 'displayport1' }
        }
    } | ConvertTo-Json -Depth 6)
    try {
        [MockDdcCiForTests]::Reset(2)
        [MockMonitorIdentityForTests]::DuplicateIdentity = $true
        Assert-Throws { & $setup -Unattended -ConfigurationFile $ambiguousSerialConfig -InstallDirectory $serialRoot -SkipRegistration } '*Profile preview failed*ambiguous*'
        Assert-HandlesReleased
    }
    finally { [MockMonitorIdentityForTests]::DuplicateIdentity = $false }

    # M5: Interactive setup writes schema 2 with StableId keys and monitors metadata, and fails closed on ambiguous monitors.
    $interactiveRoot = Join-Path $testRoot 'Interactive Schema2 App'
    $promptPlan = [ordered]@{
        'Input connected to THIS computer' = '1'
        'Input connected to the OTHER computer' = '2'
        'Enable Ctrl+Alt+1' = 'n'
        'Start Monitor Tools automatically' = 'n'
        'Install with these settings' = ''
    }
    $promptLog.Clear()
    [MockDdcCiForTests]::Reset(2)
    & $setup -InstallDirectory $interactiveRoot -SkipRegistration | Out-Null
    Assert-HandlesReleased
    $promptPlan = $null
    $interactiveSaved = Get-InstalledConfig $interactiveRoot
    Assert-Equal $interactiveSaved.schemaVersion 2 'Interactive setup writes schemaVersion 2'
    foreach ($mon in $twoMonitors) {
        $sid = [string]$mon.StableId
        Assert-Equal $interactiveSaved.profiles.'this-pc'.$sid 'displayport1' "Interactive this-pc uses StableId key $sid"
        Assert-Equal $interactiveSaved.profiles.'other-pc'.$sid 'hdmi1' "Interactive other-pc uses StableId key $sid"
        $meta = $interactiveSaved.monitors.$sid
        Assert-Equal ($null -ne $meta) $true "Interactive setup writes monitors metadata for $sid"
        Assert-Equal $meta.identityStatus ([string]$mon.IdentityStatus) 'Interactive monitors metadata records identityStatus'
        Assert-Equal $meta.model ([string]$mon.Model) 'Interactive monitors metadata records model'
        Assert-Equal $meta.serial ([string]$mon.Serial) 'Interactive monitors metadata records serial'
        Assert-Equal $meta.devicePath ([string]$mon.DevicePath) 'Interactive monitors metadata records devicePath'
        Assert-Equal $meta.calibration.status 'untested' 'Interactive monitors metadata initializes calibration as untested'
    }
    Assert-Equal ($null -eq $interactiveSaved.profiles.'this-pc'.PSObject.Properties['left']) $true 'Interactive setup does not write position keys'
    $ambiguousInteractiveRoot = Join-Path $testRoot 'Interactive Ambiguous App'
    try {
        [MockDdcCiForTests]::Reset(2)
        [MockMonitorIdentityForTests]::DuplicateIdentity = $true
        Assert-Throws { & $setup -InstallDirectory $ambiguousInteractiveRoot -SkipRegistration } '*ambiguous*'
        Assert-HandlesReleased
        Assert-Equal (Test-Path -LiteralPath $ambiguousInteractiveRoot) $false 'Ambiguous interactive setup fails before creating installation'
    }
    finally { [MockMonitorIdentityForTests]::DuplicateIdentity = $false }

    # L6: Get-DeploymentMutexName normalizes trailing slashes except drive roots, and reparse points are rejected pre-check and inside the deployment mutex.
    $setupAst = [Management.Automation.Language.Parser]::ParseFile($setup, [ref]$null, [ref]$null)
    $mutexFnAst = $setupAst.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-DeploymentMutexName' }, $true)
    Assert-Equal ($null -ne $mutexFnAst) $true 'Get-DeploymentMutexName AST must exist'
    $getMutexName = [scriptblock]::Create($mutexFnAst.Body.GetScriptBlock().ToString())
    Assert-Equal (& $getMutexName 'C:\MonitorTools\app') (& $getMutexName 'C:\MonitorTools\app\') 'Mutex name ignores single trailing backslash'
    Assert-Equal (& $getMutexName 'C:\MonitorTools\app') (& $getMutexName 'C:\MonitorTools\app///') 'Mutex name ignores multiple trailing slashes'
    Assert-Equal (& $getMutexName 'C:\') (& $getMutexName 'C:/') 'Mutex name normalizes drive root separator'
    Assert-Equal ((& $getMutexName 'C:\') -ne (& $getMutexName 'C:\MonitorTools\app')) $true 'Drive root mutex name differs from subdirectory mutex name'

    $junctionTarget = Join-Path $testRoot 'JunctionTarget'
    $junctionInstall = Join-Path $testRoot 'JunctionInstall'
    [void][IO.Directory]::CreateDirectory($junctionTarget)
    $mklinkOutput = cmd.exe /c "mklink /J `"$junctionInstall`" `"$junctionTarget`"" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Failed to create test directory junction: $mklinkOutput" }
    try {
        [MockDdcCiForTests]::Reset(1)
        Assert-Throws { & $setup -Unattended -ConfigurationFile $plain -InstallDirectory $junctionInstall -SkipRegistration } '*reparse point*'
        Assert-HandlesReleased
    }
    finally {
        if ([IO.Directory]::Exists($junctionInstall)) { [IO.Directory]::Delete($junctionInstall) }
    }
    $reparseRaceInstall = Join-Path $testRoot 'ReparseRaceInstall'
    $reparseRaceSetup = Join-Path $sourceRoot 'Install-ReparseRace.ps1'
    $mutexMarker = '$deploymentMutex = Enter-DeploymentLock -Path $InstallDirectory -WaitSeconds $DeploymentMutexWaitSeconds'
    Assert-Equal ($setupSource.Contains($mutexMarker)) $true 'Deployment mutex marker must exist'
    $junctionCommand = "cmd.exe /c `"mklink /J ``""$reparseRaceInstall``"" ``""$junctionTarget``""`" | Out-Null"
    [IO.File]::WriteAllText($reparseRaceSetup, $setupSource.Replace($mutexMarker, ($junctionCommand + [Environment]::NewLine + $mutexMarker)))
    try {
        [MockDdcCiForTests]::Reset(1)
        Assert-Throws { & $reparseRaceSetup -Unattended -ConfigurationFile $plain -InstallDirectory $reparseRaceInstall -SkipRegistration } '*reparse point*'
        Assert-HandlesReleased
        Assert-Equal @(Get-DeploymentLeftovers $reparseRaceInstall).Count 0 'Inside-mutex reparse check rejects before creating stage directory'
    }
    finally {
        if ([IO.Directory]::Exists($reparseRaceInstall)) { [IO.Directory]::Delete($reparseRaceInstall) }
    }

    # L6: Install-ProfileHotkeys.ps1 -WhatIf does not create a nonexistent Start Menu folder.
    $realHotkeyDir = Join-Path $testRoot 'RealHotkeyScripts'
    [void][IO.Directory]::CreateDirectory($realHotkeyDir)
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'Install-ProfileHotkeys.ps1') -Destination $realHotkeyDir
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'Run-Profile.ps1') -Destination $realHotkeyDir
    $realHotkeyInstaller = Join-Path $realHotkeyDir 'Install-ProfileHotkeys.ps1'
    & {
        $hotkeyState = [pscustomobject]@{ Shortcuts = (New-Object System.Collections.Generic.List[object]); DirectoryCreates = 0 }
        $expectedPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
        $fakeHotkeyShell = [pscustomobject]@{}
        $fakeHotkeyShell | Add-Member -MemberType ScriptMethod -Name CreateShortcut -Value {
            param($path)
            $sc = [pscustomobject]@{ Path = $path; TargetPath = ''; Arguments = ''; WorkingDirectory = ''; Description = ''; IconLocation = ''; Hotkey = ''; Saved = $false }
            $sc | Add-Member -MemberType ScriptMethod -Name Save -Value { $this.Saved = $true }
            $hotkeyState.Shortcuts.Add($sc)
            return $sc
        }
        function Test-Path { param([string]$LiteralPath, [string]$PathType) return ($LiteralPath -ieq $expectedPs) }
        function New-Item { param([string]$ItemType, [switch]$Force, [string]$Path) $hotkeyState.DirectoryCreates++ }
        function New-Object { param([string]$ComObject) Assert-Equal $ComObject 'WScript.Shell' 'Unexpected COM object'; return $fakeHotkeyShell }

        & $realHotkeyInstaller -WhatIf | Out-Null
        Assert-Equal $hotkeyState.DirectoryCreates 0 'WhatIf must not create nonexistent Start Menu folder'
        Assert-Equal $hotkeyState.Shortcuts.Count 0 'WhatIf must not create shortcuts'

        & $realHotkeyInstaller | Out-Null
        Assert-Equal $hotkeyState.DirectoryCreates 1 'Install creates nonexistent Start Menu folder once'
        Assert-Equal $hotkeyState.Shortcuts.Count 2 'Install creates both profile shortcuts'
    }

    Write-Output 'PASS: H1, H3, M5, L1, and L6 setup script regressions'
}
finally {
    $env:MONITOR_TOOLS_STANDIN_LOG = $previousTrayLog
    foreach ($root in @($installedRoot, $hotkeyRoot)) {
        try { Stop-MonitorToolsProcesses -Root $root -Confirm:$false } catch { Write-Warning $_.Exception.Message }
    }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path -Leaf $resolved) -notmatch '^monitor-tools-install-[0-9a-f]{32}$') {
        throw 'Refusing to remove a directory outside this setup test.'
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
