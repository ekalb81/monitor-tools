[CmdletBinding()]
param(
    [string]$InstallDirectory,
    [switch]$Unattended,
    [string]$ConfigurationFile,
    [switch]$EnableHotkeys,
    [switch]$StartAtLogin,
    [switch]$PreserveRegistration,
    [switch]$SkipRegistration,
    # SHA-256 of the exact profile bytes the caller read, or 'absent' when no profile file existed.
    [ValidatePattern('^([0-9a-fA-F]{64}|absent)$')][string]$ExpectedConfigurationHash,
    [ValidateRange(1, 300)][int]$DeploymentMutexWaitSeconds = 60,
    [Parameter(DontShow = $true)][switch]$TestFailureAfterActivation,
    [Parameter(DontShow = $true)][switch]$TestFailureBeforeActivation,
    [Parameter(DontShow = $true)][switch]$TestInterruptBetweenMoves,
    [Parameter(DontShow = $true)][switch]$TestCleanupFailure,
    [Parameter(DontShow = $true)][switch]$TestRollbackFailure,
    # With -SkipRegistration, stands in for the sign-in (Run) command so tests never read the registry.
    [Parameter(DontShow = $true)][string]$TestStartupCommand,
    [Parameter(DontShow = $true)][ValidateSet('', 'Elevated', 'NotElevated')][string]$TestElevation = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$configurationChangedMessage = 'Profiles changed while setup was open. Run setup again to use the latest settings.'

function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $false)
    $hint = if ($Default) { 'Y/n' } else { 'y/N' }
    while ($true) {
        $answer = (Read-Host "$Prompt [$hint]").Trim().ToLowerInvariant()
        if ($answer -eq '') { return $Default }
        if ($answer -in @('y', 'yes')) { return $true }
        if ($answer -in @('n', 'no')) { return $false }
        Write-Host 'Enter y or n.'
    }
}

function Read-MonitorInput {
    param([string]$Prompt)
    $inputs = @('displayport1', 'hdmi1', 'hdmi2', 'displayport2', 'dvi1', 'dvi2', 'vga1')
    while ($true) {
        $answer = (Read-Host $Prompt).Trim().ToLowerInvariant()
        if ($answer -match '^[1-7]$') { return $inputs[[int]$answer - 1] }
        if ($inputs -contains $answer -or $answer -match '^0x[0-9a-f]{1,2}$') { return $answer }
        Write-Host 'Choose 1-7, enter an input name shown above, or enter a hardware-tested hex code (such as 0x05).'
    }
}

function Get-HotkeyAssignments {
    param([Parameter(Mandatory = $true)]$Config)
    $property = $Config.PSObject.Properties['hotkeys']
    if ($null -eq $property) {
        $settings = $Config.PSObject.Properties['settings']
        if ($null -ne $settings -and $null -ne $settings.Value -and $settings.Value -is [pscustomobject]) {
            $property = $settings.Value.PSObject.Properties['hotkeys']
        }
    }
    if ($null -eq $property -or $null -eq $property.Value -or $property.Value -isnot [pscustomobject]) { return @() }
    return @($property.Value.PSObject.Properties)
}

function ConvertTo-CurrentConfiguration {
    param(
        [Parameter(Mandatory = $true)][string]$Json,
        # Preserve: keep hotkeys exactly. Enable: add the defaults only when none exist. Disable: remove them.
        [ValidateSet('Preserve', 'Enable', 'Disable')][string]$HotkeyMode = 'Preserve'
    )
    $config = $Json | ConvertFrom-Json
    # Validate before migration so a future schema is rejected rather than silently downgraded.
    Test-MonitorToolsConfig -Config $config | Out-Null
    if ($null -eq $config.PSObject.Properties['schemaVersion']) {
        $config | Add-Member -NotePropertyName schemaVersion -NotePropertyValue 2
    }
    else { $config.schemaVersion = 2 }
    $settingsProperty = $config.PSObject.Properties['settings']
    $settingsObject = if ($null -ne $settingsProperty -and $settingsProperty.Value -is [pscustomobject]) { $settingsProperty.Value } else { $null }
    $legacyHotkeysProperty = if ($null -ne $settingsObject) { $settingsObject.PSObject.Properties['hotkeys'] } else { $null }
    if ($HotkeyMode -in @('Preserve', 'Enable') -and $null -eq $config.PSObject.Properties['hotkeys'] -and $null -ne $legacyHotkeysProperty) {
        $config | Add-Member -NotePropertyName hotkeys -NotePropertyValue $legacyHotkeysProperty.Value
    }
    if ($null -ne $legacyHotkeysProperty) {
        $settingsObject.PSObject.Properties.Remove('hotkeys')
    }
    if ($HotkeyMode -eq 'Enable' -and @(Get-HotkeyAssignments -Config $config).Count -eq 0) {
        $defaults = [pscustomobject][ordered]@{ 'this-pc' = 'Ctrl+Alt+1'; 'other-pc' = 'Ctrl+Alt+2' }
        if ($null -eq $config.PSObject.Properties['hotkeys']) {
            $config | Add-Member -NotePropertyName hotkeys -NotePropertyValue $defaults
        }
        else { $config.hotkeys = $defaults }
    }
    elseif ($HotkeyMode -eq 'Disable' -and $null -ne $config.PSObject.Properties['hotkeys']) {
        $config.PSObject.Properties.Remove('hotkeys')
    }
    return ($config | ConvertTo-Json -Depth 20)
}

function Assert-SafeSiblingPath {
    param([string]$Candidate, [string]$Parent, [string]$ExpectedPrefix)
    $resolvedCandidate = [IO.Path]::GetFullPath($Candidate)
    $resolvedParent = [IO.Path]::GetFullPath($Parent).TrimEnd('\') + '\'
    if (-not $resolvedCandidate.StartsWith($resolvedParent, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path -Leaf $resolvedCandidate) -notlike "$ExpectedPrefix*") {
        throw "Refusing to modify unexpected staging path '$resolvedCandidate'."
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose(); $stream.Dispose() }
}

function Test-ConfigurationExpectation {
    param([byte[]]$Bytes, [Parameter(Mandatory = $true)][string]$ExpectedHash)
    if ($ExpectedHash -eq 'absent') { return ($null -eq $Bytes) }
    if ($null -eq $Bytes) { return $false }
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { $actual = [BitConverter]::ToString($algorithm.ComputeHash($Bytes)).Replace('-', '') }
    finally { $algorithm.Dispose() }
    return $actual.Equals($ExpectedHash, [StringComparison]::OrdinalIgnoreCase)
}

function Get-DeploymentMutexName {
    param([string]$Path)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($fullPath)
    if (-not [string]::IsNullOrEmpty($root) -and $fullPath.Length -gt $root.Length) {
        $fullPath = $fullPath.TrimEnd('\', '/')
    }
    elseif ([string]::IsNullOrEmpty($root)) {
        $fullPath = $fullPath.TrimEnd('\', '/')
    }
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try {
        $material = [Text.Encoding]::UTF8.GetBytes($fullPath.ToUpperInvariant())
        $key = [BitConverter]::ToString($algorithm.ComputeHash($material)).Replace('-', '')
        return 'Local\MonitorTools.Install.' + $key
    }
    finally { $algorithm.Dispose() }
}

function Enter-DeploymentLock {
    param([string]$Path, [int]$WaitSeconds)
    $mutex = [Threading.Mutex]::new($false, (Get-DeploymentMutexName -Path $Path))
    $locked = $false
    try { $locked = $mutex.WaitOne($WaitSeconds * 1000) }
    catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) {
        $mutex.Dispose()
        throw "Another Monitor Tools setup is updating '$Path'. Try again after it finishes."
    }
    return $mutex
}

function Exit-DeploymentLock {
    param([Threading.Mutex]$Mutex)
    try { $Mutex.ReleaseMutex() } finally { $Mutex.Dispose() }
}

function Test-RecognizedInstallation {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $manifestPath = Join-Path $Path 'install-manifest.json'
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try { if ((Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json).product -eq 'Monitor Tools') { return $true } } catch { }
    }
    return (Test-Path -LiteralPath (Join-Path $Path 'Switch-MonitorInput.ps1') -PathType Leaf) -and
        (Test-Path -LiteralPath (Join-Path $Path 'Install.ps1') -PathType Leaf)
}

function Restore-InterruptedInstallation {
    param([string]$Target, [string]$Parent, [string]$Leaf)
    # A setup stopped between its two directory moves leaves no app directory and the previous
    # installation in a rollback sibling. Put the newest one that belongs here back before deciding
    # anything else. A rollback with an unreadable or foreign manifest is never restored.
    if (Test-Path -LiteralPath $Target) { return }
    $candidates = @(Get-MonitorToolsDeploymentSiblings -InstallDirectory $Target -Kind rollback |
        ForEach-Object { Get-MonitorToolsSiblingInfo -Directory $_ -InstallDirectory $Target } |
        Where-Object { $_.Owner -eq 'ours' } | Sort-Object -Property Time -Descending)
    if ($candidates.Count -eq 0) { return }
    $source = $candidates[0].Directory.FullName
    Assert-SafeSiblingPath $source $Parent ('.' + $Leaf + '.rollback-')
    if (Test-MonitorToolsContainsReparsePoint -Path $source) { throw "The interrupted installation at '$source' contains a reparse point and cannot be restored safely." }
    Move-Item -LiteralPath $source -Destination $Target
    Write-Warning "Restored the previous installation from an interrupted setup ($source)."
}

function Remove-DeploymentSibling {
    param([string]$Path, [string]$Parent, [string]$ExpectedPrefix, [switch]$InjectFailure)
    # This run's own staging folders are housekeeping: report a failure, never fail the installation.
    try {
        if ($InjectFailure) { throw 'Injected cleanup failure.' }
        Assert-SafeSiblingPath $Path $Parent $ExpectedPrefix
        if (Test-MonitorToolsContainsReparsePoint -Path $Path) { throw 'It contains a reparse point.' }
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
    catch { Write-Warning "Could not remove temporary setup folder '$Path': $($_.Exception.Message) The next setup will try again." }
}

function Remove-StaleDeploymentSiblings {
    param([string]$Target)
    # Rollbacks are deleted only when the current installation verifies against its own manifest,
    # because otherwise a rollback may be the only good copy.
    $intact = Test-MonitorToolsInstallationIntact -Root $Target
    Remove-MonitorToolsDeploymentSiblings -InstallDirectory $Target -IncludeRollbacks:$intact -Confirm:$false
    if (-not $intact) {
        $rollbacks = @(Get-MonitorToolsDeploymentSiblings -InstallDirectory $Target -Kind rollback)
        if ($rollbacks.Count -gt 0) {
            Write-Warning "Previous Monitor Tools files were kept because '$Target' does not pass verification: $(($rollbacks | ForEach-Object FullName) -join ', ')"
        }
    }
}

function Remove-DroppedManagedFiles {
    param([string]$Stage, [string]$PreviousManifestPath, [Collections.Generic.IEnumerable[string]]$CurrentPaths)
    # Files that an earlier release installed but this release no longer ships would otherwise remain
    # forever. Remove only paths the previous manifest lists; unlisted user files are never touched.
    if (-not [IO.File]::Exists($PreviousManifestPath)) { return }
    try { $previous = [IO.File]::ReadAllText($PreviousManifestPath) | ConvertFrom-Json }
    catch { Write-Warning "The previous installation manifest could not be read; files it listed were kept."; return }
    if ([string](Get-MonitorToolsProperty $previous 'product') -ne 'Monitor Tools') { return }
    $current = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in $CurrentPaths) { [void]$current.Add($path.Replace('\', '/').Trim('/')) }
    $stageRoot = [IO.Path]::GetFullPath($Stage).TrimEnd('\')
    $stagePrefix = $stageRoot + '\'
    foreach ($entry in @(Get-MonitorToolsProperty $previous 'files' @())) {
        $relative = ([string](Get-MonitorToolsProperty $entry 'path' '')).Replace('\', '/').Trim('/')
        if ([string]::IsNullOrWhiteSpace($relative) -or $current.Contains($relative)) { continue }
        $candidate = [IO.Path]::GetFullPath((Join-Path $stageRoot $relative))
        if (-not $candidate.StartsWith($stagePrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove unsafe manifest path '$relative'."
        }
        if (-not [IO.File]::Exists($candidate)) { continue }
        [IO.File]::Delete($candidate)
        $directory = [IO.Path]::GetDirectoryName($candidate)
        while ($directory.StartsWith($stagePrefix, [StringComparison]::OrdinalIgnoreCase) -and
            [IO.Directory]::Exists($directory) -and @([IO.Directory]::EnumerateFileSystemEntries($directory)).Count -eq 0) {
            [IO.Directory]::Delete($directory)
            $directory = [IO.Path]::GetDirectoryName($directory)
        }
    }
}

$requiredFiles = @(
    'Switch-MonitorInput.ps1', 'Run-Profile.ps1', 'Install-ProfileHotkeys.ps1',
    'Install.ps1', 'Repair.ps1', 'Uninstall.ps1', 'MonitorTools.Common.ps1', 'Setup.cmd',
    'This-PC.cmd', 'Other-PC.cmd', 'Switch-To-This-PC.cmd', 'Switch-To-Other-PC.cmd',
    'README.md', 'VERSION'
)
foreach ($name in $requiredFiles) {
    if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $name) -PathType Leaf)) {
        throw "Setup is missing '$name'. Extract the entire download before running Setup.cmd."
    }
}
. (Join-Path $PSScriptRoot 'MonitorTools.Common.ps1')

$defaultInstallDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Monitor Tools\app'
if ([string]::IsNullOrWhiteSpace($InstallDirectory)) { $InstallDirectory = $defaultInstallDirectory }
$InstallDirectory = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallDirectory)
$installParent = Split-Path -Parent $InstallDirectory
$leaf = Split-Path -Leaf $InstallDirectory

# Recover from an interrupted deployment and sweep leftovers before reading the installation.
$recoveryLock = Enter-DeploymentLock -Path $InstallDirectory -WaitSeconds $DeploymentMutexWaitSeconds
try {
    Restore-InterruptedInstallation -Target $InstallDirectory -Parent $installParent -Leaf $leaf
    Remove-StaleDeploymentSiblings -Target $InstallDirectory
}
finally { Exit-DeploymentLock $recoveryLock }

# One precedence for choosing the profile file, shared with the setup window (Setup.cs mirrors it).
$configLocation = Resolve-MonitorToolsConfigLocation -InstallDirectory $InstallDirectory -DefaultInstallDirectory $defaultInstallDirectory
$dataDirectory = $configLocation.DataDirectory
$configPath = $configLocation.ConfigPath
$legacyConfigPath = $configLocation.LegacyConfigPath
$legacyConfigBytes = if (Test-Path -LiteralPath $legacyConfigPath -PathType Leaf) {
    [IO.File]::ReadAllBytes($legacyConfigPath)
}
else { $null }
$switchPath = Join-Path $PSScriptRoot 'Switch-MonitorInput.ps1'

if (Test-Path -LiteralPath $InstallDirectory) {
    if (Test-MonitorToolsContainsReparsePoint -Path $InstallDirectory) {
        throw "InstallDirectory contains a reparse point and cannot be upgraded safely: $InstallDirectory"
    }
    if (Test-Path -LiteralPath $InstallDirectory -PathType Container) {
        $existingItems = @(Get-ChildItem -LiteralPath $InstallDirectory -Force)
        if ($existingItems.Count -gt 0 -and -not (Test-RecognizedInstallation -Path $InstallDirectory)) {
            throw "InstallDirectory '$InstallDirectory' is not empty and is not a recognized Monitor Tools installation. Choose a new folder."
        }
    }
}

$existingConfigPath = $configLocation.ExistingConfigPath
$observedConfigPath = $configLocation.ObservedConfigPath
$observedConfigBytes = if ([IO.File]::Exists($observedConfigPath)) { [IO.File]::ReadAllBytes($observedConfigPath) } else { $null }
$checkExpectedConfiguration = -not [string]::IsNullOrWhiteSpace($ExpectedConfigurationHash)
# The caller built its choices from the profiles it read; refuse to replace a newer save.
if ($checkExpectedConfiguration -and -not (Test-ConfigurationExpectation -Bytes $observedConfigBytes -ExpectedHash $ExpectedConfigurationHash)) {
    throw $configurationChangedMessage
}

Write-Host "`nMonitor Tools Setup"
Write-Host "Application location: $InstallDirectory"
Write-Host "Configuration location: $configPath"
Write-Host 'Setup reads monitors and previews your choices. It does not switch inputs.'
$monitors = @()
if (-not $PreserveRegistration) {
    Write-Host "`nDetecting monitors..."
    $monitors = @(& $switchPath -List -PassThru)
    $monitors | Format-Table Index, Position, Description, CurrentInputName -AutoSize | Out-Host
}

$keepProfiles = $false
if ($Unattended -and [string]::IsNullOrWhiteSpace($ConfigurationFile)) {
    if ($null -eq $existingConfigPath) { throw 'Unattended setup requires ConfigurationFile for a new installation.' }
    $keepProfiles = $true
}
elseif (-not $Unattended -and $null -ne $existingConfigPath) {
    Write-Host "Existing profiles found: $existingConfigPath"
    $keepProfiles = Read-YesNo 'Keep these profiles while updating the installed files?' -Default $true
}

if (-not [string]::IsNullOrWhiteSpace($ConfigurationFile)) {
    $configJson = [IO.File]::ReadAllText($ConfigurationFile)
}
elseif ($keepProfiles) {
    $configJson = [IO.File]::ReadAllText($existingConfigPath)
}
else {
    foreach ($monitor in $monitors) {
        if ($monitor.IdentityStatus -eq 'ambiguous') {
            throw "Monitor $($monitor.Position) ($($monitor.Description)) has an ambiguous hardware identity ($($monitor.StableId)). Reconnect or rebind the monitor before installing."
        }
    }
    $thisPc = [ordered]@{}
    $otherPc = [ordered]@{}
    $monitorsMetadata = [ordered]@{}
    Write-Host "`nChoose the input connected to each computer, for each monitor:"
    foreach ($monitor in $monitors) {
        Write-Host "`n$($monitor.Position): $($monitor.Description) [$($monitor.DisplayDevice)]"
        $stableId = [string]$monitor.StableId
        $thisPc[$stableId] = Read-MonitorInput 'Input connected to THIS computer'
        $otherPc[$stableId] = Read-MonitorInput 'Input connected to the OTHER computer'
        $label = if (-not [string]::IsNullOrWhiteSpace([string]$monitor.Position)) { [string]$monitor.Position }
        elseif (-not [string]::IsNullOrWhiteSpace([string]$monitor.Model)) { [string]$monitor.Model }
        elseif (-not [string]::IsNullOrWhiteSpace([string]$monitor.Description)) { [string]$monitor.Description }
        else { $stableId }
        $monitorsMetadata[$stableId] = [ordered]@{
            label = $label
            identityStatus = [string]$monitor.IdentityStatus
            model = $monitor.Model
            serial = $monitor.Serial
            devicePath = $monitor.DevicePath
            calibration = [ordered]@{ status = 'untested' }
        }
    }
    $configJson = [ordered]@{
        schemaVersion = 2
        monitors = $monitorsMetadata
        profiles = [ordered]@{ 'this-pc' = $thisPc; 'other-pc' = $otherPc }
    } | ConvertTo-Json -Depth 6
}

$trayAvailable = Test-Path -LiteralPath (Join-Path $PSScriptRoot 'app\MonitorTools.exe') -PathType Leaf
if ($trayAvailable -and -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'app\MonitorTools.Worker.exe') -PathType Leaf)) {
    throw 'Setup is missing app\MonitorTools.Worker.exe. Download the complete setup package.'
}
$existingHotkeys = @(Get-HotkeyAssignments -Config ($configJson | ConvertFrom-Json))
$hotkeysAnswered = $null
if (-not $Unattended -and $existingHotkeys.Count -eq 0 -and $null -ne $existingConfigPath -and -not $keepProfiles) {
    # New profiles were chosen: offer the saved hotkeys whose profile still exists in the new set.
    $newProfiles = @((($configJson | ConvertFrom-Json).profiles).PSObject.Properties.Name)
    $savedConfig = $null
    try { $savedConfig = [IO.File]::ReadAllText($existingConfigPath) | ConvertFrom-Json } catch { }
    if ($null -ne $savedConfig) {
        $existingHotkeys = @(Get-HotkeyAssignments -Config $savedConfig | Where-Object { $newProfiles -contains $_.Name })
    }
    if ($existingHotkeys.Count -gt 0) {
        $hotkeyList = ($existingHotkeys | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '
        if (Read-YesNo "Keep the existing hotkeys ($hotkeyList)?" -Default $true) {
            $carried = $configJson | ConvertFrom-Json
            $carriedHotkeys = [pscustomobject]@{}
            foreach ($entry in $existingHotkeys) { $carriedHotkeys | Add-Member -NotePropertyName $entry.Name -NotePropertyValue $entry.Value }
            $carried | Add-Member -NotePropertyName hotkeys -NotePropertyValue $carriedHotkeys -Force
            $configJson = $carried | ConvertTo-Json -Depth 20
            $hotkeysAnswered = 'Preserve'
        }
        else { $existingHotkeys = @(); $hotkeysAnswered = 'Disable' }
    }
}
# Repair never changes hotkeys. Explicit choices passed with a configuration file (the setup window)
# win. Otherwise existing hotkeys are kept unless the user declines them, and the defaults are added
# only when no hotkeys exist and the user enables them.
$hotkeyMode = if ($PreserveRegistration) { 'Preserve' }
elseif ($null -ne $hotkeysAnswered) { $hotkeysAnswered }
elseif ($Unattended) {
    if ($EnableHotkeys) { 'Enable' }
    elseif (-not [string]::IsNullOrWhiteSpace($ConfigurationFile)) { 'Disable' }
    else { 'Preserve' }
}
elseif ($existingHotkeys.Count -gt 0) {
    $hotkeyList = ($existingHotkeys | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', '
    if (Read-YesNo "Keep the existing hotkeys ($hotkeyList)?" -Default $true) { 'Preserve' } else { 'Disable' }
}
elseif (Read-YesNo 'Enable Ctrl+Alt+1 / Ctrl+Alt+2 after testing both directions?') { 'Enable' }
else { 'Disable' }
$hotkeysActive = ($hotkeyMode -eq 'Enable') -or ($hotkeyMode -eq 'Preserve' -and $existingHotkeys.Count -gt 0)
# Without the tray, enabled hotkeys are provided by legacy shortcuts and saved assignments stay untouched.
$configurationHotkeyMode = if (-not $trayAvailable -and $hotkeyMode -eq 'Enable') { 'Preserve' } else { $hotkeyMode }

# Sign-in startup counts as existing only when it launches this installation's tray.
$startupCommand = if ($SkipRegistration) { $TestStartupCommand }
else {
    $runEntry = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name MonitorTools -ErrorAction SilentlyContinue
    if ($null -ne $runEntry) { [string]$runEntry.MonitorTools } else { $null }
}
$existingStartup = Test-MonitorToolsStartupCommand -Command $startupCommand -Root $InstallDirectory
$startTray = if ($PreserveRegistration) { $existingStartup }
elseif ($Unattended) {
    if ($StartAtLogin) { $true }
    elseif (-not [string]::IsNullOrWhiteSpace($ConfigurationFile)) { $false }
    else { $existingStartup }
}
elseif ($trayAvailable) { Read-YesNo 'Start Monitor Tools automatically when you sign in?' -Default $true }
else { $false }
$configJson = ConvertTo-CurrentConfiguration -Json $configJson -HotkeyMode $configurationHotkeyMode
Test-MonitorToolsConfig -Config ($configJson | ConvertFrom-Json) | Out-Null

if (-not $PreserveRegistration) {
    Write-Host "`nReview profiles (no input changes):"
    $previewPath = [IO.Path]::GetTempFileName()
    try {
        # Saved settings for a monitor that is asleep or unplugged are kept, but a preview can only
        # resolve monitors in the inventory read above. Leave those stable IDs out of the preview copy
        # only; position, index, and 'all' keys are previewed exactly as written.
        $previewConfig = $configJson | ConvertFrom-Json
        $savedMonitors = Get-MonitorToolsProperty $previewConfig 'monitors'
        $detectedIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        foreach ($monitor in $monitors) { if ($null -ne $monitor.StableId) { [void]$detectedIds.Add([string]$monitor.StableId) } }
        $undetected = New-Object System.Collections.Generic.List[string]
        foreach ($profileProperty in @($previewConfig.profiles.PSObject.Properties)) {
            foreach ($assignment in @($profileProperty.Value.PSObject.Properties)) {
                if ($assignment.Name -match '^id-[0-9a-f]{20}$' -and -not $detectedIds.Contains($assignment.Name)) {
                    $serialFallbackEligible = $false
                    if ($savedMonitors -is [pscustomobject]) {
                        $savedEntry = Get-MonitorToolsProperty $savedMonitors $assignment.Name
                        if ($savedEntry -is [pscustomobject]) {
                            $savedStatus = [string](Get-MonitorToolsProperty $savedEntry 'identityStatus' '')
                            $savedSerial = [string](Get-MonitorToolsProperty $savedEntry 'serial' '')
                            if ($savedStatus -ieq 'edid-serial' -and -not [string]::IsNullOrWhiteSpace($savedSerial)) {
                                $savedModelRaw = Get-MonitorToolsProperty $savedEntry 'model' $null
                                $savedModel = if ($savedModelRaw -isnot [string] -or [string]::IsNullOrWhiteSpace($savedModelRaw)) { $null } else { $savedModelRaw.Trim() }
                                $serial = $savedSerial.Trim()
                                $serialFallbackEligible = @($monitors | Where-Object {
                                    -not [string]::IsNullOrWhiteSpace([string]$_.Serial) -and
                                    ([string]$_.Serial).Trim() -ieq $serial -and
                                    ($null -eq $savedModel -or ([string]$_.Model).Trim() -ieq $savedModel) -and
                                    @('edid-serial', 'ambiguous') -icontains [string]$_.IdentityStatus -and
                                    -not $savedMonitors.PSObject.Properties[[string]$_.StableId]
                                }).Count -gt 0
                            }
                        }
                    }
                    if (-not $serialFallbackEligible) {
                        $profileProperty.Value.PSObject.Properties.Remove($assignment.Name)
                        if (-not $undetected.Contains($assignment.Name)) { $undetected.Add($assignment.Name) }
                    }
                }
            }
        }
        if ($undetected.Count -gt 0) {
            $names = foreach ($id in $undetected) {
                $label = [string](Get-MonitorToolsProperty (Get-MonitorToolsProperty $savedMonitors $id) 'label' '')
                if ([string]::IsNullOrWhiteSpace($label)) { $id } else { "$label ($id)" }
            }
            Write-Warning "Not currently detected: $($names -join ', '). Their saved settings are kept but were not previewed."
        }
        [IO.File]::WriteAllText($previewPath, ($previewConfig | ConvertTo-Json -Depth 20))
        foreach ($profileProperty in @($previewConfig.profiles.PSObject.Properties)) {
            if (@($profileProperty.Value.PSObject.Properties).Count -eq 0) {
                Write-Host "Profile '$($profileProperty.Name)' has no detected monitors and was not previewed."
                continue
            }
            try { & $switchPath -Profile $profileProperty.Name -ConfigPath $previewPath -WhatIf | Out-Host }
            catch { throw "Profile preview failed: $($_.Exception.Message) Installed files have not been changed." }
        }
    }
    finally { Remove-Item -LiteralPath $previewPath -Force -ErrorAction SilentlyContinue }
}

Write-Host 'A preview checks assignments, not physical switching or the return path.'
Write-Host "Install hotkeys: $hotkeysActive"
Write-Host "Start at sign-in: $startTray"
if (-not $Unattended -and -not (Read-YesNo 'Install with these settings?' -Default $true)) {
    Write-Host 'Setup cancelled. Installed files and shortcuts were not changed.'
    return
}

[void][IO.Directory]::CreateDirectory($installParent)
$stagePath = Join-Path $installParent ('.' + $leaf + '.stage-' + [Guid]::NewGuid().ToString('N'))
$rollbackPath = Join-Path $installParent ('.' + $leaf + '.rollback-' + [Guid]::NewGuid().ToString('N'))
Assert-SafeSiblingPath $stagePath $installParent ('.' + $leaf + '.stage-')
Assert-SafeSiblingPath $rollbackPath $installParent ('.' + $leaf + '.rollback-')
$appActivated = $false
$oldMoved = $false
$installSucceeded = $false
$previousConfig = $null
$configurationMutex = $null
$configurationLocked = $false
$configurationWriteStarted = $false
$trayWasRunning = $false
$processStopAttempted = $false
$rollbackFailed = $false
$deploymentMutex = Enter-DeploymentLock -Path $InstallDirectory -WaitSeconds $DeploymentMutexWaitSeconds

try {
    if ((Test-Path -LiteralPath $InstallDirectory) -and (Test-MonitorToolsContainsReparsePoint -Path $InstallDirectory)) {
        throw "InstallDirectory contains a reparse point and cannot be upgraded safely: $InstallDirectory"
    }
    [void][IO.Directory]::CreateDirectory($stagePath)
    if (Test-Path -LiteralPath $InstallDirectory -PathType Container) {
        foreach ($existingItem in @(Get-ChildItem -LiteralPath $InstallDirectory -Force)) {
            Copy-Item -LiteralPath $existingItem.FullName -Destination $stagePath -Recurse -Force
        }
    }
    $managedPaths = New-Object System.Collections.Generic.List[string]
    $files = @($requiredFiles | ForEach-Object { Get-Item -LiteralPath (Join-Path $PSScriptRoot $_) })
    foreach ($name in @('TESTING-NOTES.md', 'LICENSE', 'Export-Diagnostics.ps1', 'monitor-compatibility.json',
            'Setup.exe', 'docs', 'examples', 'app')) {
        $optionalPath = Join-Path $PSScriptRoot $name
        if (Test-Path -LiteralPath $optionalPath) {
            if ((Get-Item -LiteralPath $optionalPath) -is [IO.DirectoryInfo]) {
                $files += @(Get-ChildItem -LiteralPath $optionalPath -File -Recurse)
            }
            else { $files += @(Get-Item -LiteralPath $optionalPath) }
        }
    }
    foreach ($file in $files) {
        $relativePath = $file.FullName.Substring($PSScriptRoot.Length).TrimStart('\', '/')
        $destination = Join-Path $stagePath $relativePath
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
        Copy-Item -LiteralPath $file.FullName -Destination $destination -Force
        $managedPaths.Add($relativePath.Replace('\', '/'))
    }
    [IO.File]::WriteAllText((Join-Path $stagePath 'config-path.txt'), [IO.Path]::GetFullPath($configPath))
    $managedPaths.Add('config-path.txt')
    Remove-DroppedManagedFiles -Stage $stagePath -PreviousManifestPath (Join-Path $stagePath 'install-manifest.json') -CurrentPaths $managedPaths
    $manifestFiles = @($managedPaths | Select-Object -Unique | ForEach-Object {
        $managedFile = Get-Item -LiteralPath (Join-Path $stagePath $_)
        [ordered]@{
            path = $_
            sha256 = Get-Sha256 -Path $managedFile.FullName
        }
    })
    [IO.File]::WriteAllText((Join-Path $stagePath 'install-manifest.json'), ([ordered]@{
        product = 'Monitor Tools'; version = (Get-Content -LiteralPath (Join-Path $stagePath 'VERSION') -Raw).Trim()
        installDirectory = [IO.Path]::GetFullPath($InstallDirectory)
        configPath = [IO.Path]::GetFullPath($configPath)
        installedAtUtc = [DateTime]::UtcNow.ToString('o'); files = $manifestFiles
    } | ConvertTo-Json -Depth 5))

    # Serialize deployment with editor/script saves and reject choices based on stale profiles.
    $configurationHash = [Security.Cryptography.SHA256]::Create()
    try {
        $configurationKey = [BitConverter]::ToString($configurationHash.ComputeHash(
            [Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($configPath).ToUpperInvariant()))).Replace('-', '')
    }
    finally { $configurationHash.Dispose() }
    $configurationMutex = [Threading.Mutex]::new($false, ('Local\MonitorTools.Config.' + $configurationKey))
    try { $configurationLocked = $configurationMutex.WaitOne(5000) }
    catch [Threading.AbandonedMutexException] { $configurationLocked = $true }
    if (-not $configurationLocked) { throw 'Another process is saving profiles. Run setup again after it completes.' }
    $currentConfigBytes = if ([IO.File]::Exists($observedConfigPath)) { [IO.File]::ReadAllBytes($observedConfigPath) } else { $null }
    $configurationChanged = ($null -eq $observedConfigBytes) -ne ($null -eq $currentConfigBytes)
    if (-not $configurationChanged -and $null -ne $observedConfigBytes) {
        $configurationChanged = [Convert]::ToBase64String($observedConfigBytes) -cne [Convert]::ToBase64String($currentConfigBytes)
    }
    if (-not $configurationChanged -and $checkExpectedConfiguration) {
        $configurationChanged = -not (Test-ConfigurationExpectation -Bytes $currentConfigBytes -ExpectedHash $ExpectedConfigurationHash)
    }
    if ($configurationChanged) { throw $configurationChangedMessage }

    # Every check that can reject the installation has passed; only now stop the running application.
    # Holding the configuration lock keeps a tray save from landing between the check and the write.
    $trayWasRunning = Test-MonitorToolsTrayRunning -Root $InstallDirectory
    $processStopAttempted = $true
    Stop-MonitorToolsProcesses -Root $InstallDirectory
    $previousConfig = if ([IO.File]::Exists($configPath)) { [IO.File]::ReadAllBytes($configPath) } else { $null }
    if (Test-Path -LiteralPath $InstallDirectory) {
        Move-Item -LiteralPath $InstallDirectory -Destination $rollbackPath
        $oldMoved = $true
    }
    # Simulates setup being killed between the moves; the next run must restore the rollback.
    if ($TestInterruptBetweenMoves) { [Environment]::Exit(3) }
    if ($TestFailureBeforeActivation) { throw 'Injected failure before application activation.' }
    Move-Item -LiteralPath $stagePath -Destination $InstallDirectory
    $appActivated = $true
    if ($TestFailureAfterActivation) { throw 'Injected failure after application activation.' }

    [void][IO.Directory]::CreateDirectory($dataDirectory)
    $configurationWriteStarted = $true
    Save-MonitorToolsConfig -Config ($configJson | ConvertFrom-Json) -Path $configPath | Out-Null
    if ($null -ne $legacyConfigBytes -and -not $legacyConfigPath.Equals($configPath, [StringComparison]::OrdinalIgnoreCase)) {
        $legacyBackup = "$configPath.legacy-$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture)).bak"
        [IO.File]::WriteAllBytes($legacyBackup, $legacyConfigBytes)
        Remove-Item -LiteralPath $legacyConfigPath -Force -ErrorAction SilentlyContinue
    }

    if (-not $SkipRegistration -and $hotkeysActive -and -not $trayAvailable) {
        & (Join-Path $InstallDirectory 'Install-ProfileHotkeys.ps1') | Out-Host
    }
    elseif (-not $SkipRegistration) {
        & (Join-Path $InstallDirectory 'Install-ProfileHotkeys.ps1') -Uninstall -ErrorAction SilentlyContinue | Out-Null
    }

    if (-not $SkipRegistration) {
        $version = (Get-Content -LiteralPath (Join-Path $InstallDirectory 'VERSION') -Raw).Trim()
        $powerShellPath = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
        $uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\MonitorTools'
        [void](New-Item -Path $uninstallKey -Force)
        $uninstallCommand = '"' + $powerShellPath + '" -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $InstallDirectory 'Uninstall.ps1') + '"'
        $repairCommand = '"' + $powerShellPath + '" -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $InstallDirectory 'Repair.ps1') + '"'
        foreach ($property in ([ordered]@{
                DisplayName = 'Monitor Tools'; DisplayVersion = $version; Publisher = 'Monitor Tools'
                InstallLocation = $InstallDirectory; DisplayIcon = (Join-Path $InstallDirectory 'app\MonitorTools.exe')
                UninstallString = $uninstallCommand; QuietUninstallString = $uninstallCommand + ' -Quiet'
                ModifyPath = $repairCommand
            }).GetEnumerator()) {
            [void](New-ItemProperty -Path $uninstallKey -Name $property.Key -Value $property.Value -PropertyType String -Force)
        }
        [void](New-ItemProperty -Path $uninstallKey -Name NoModify -Value 0 -PropertyType DWord -Force)
        [void](New-ItemProperty -Path $uninstallKey -Name NoRepair -Value 0 -PropertyType DWord -Force)
        $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
        if ($startTray -and (Test-Path -LiteralPath (Join-Path $InstallDirectory 'app\MonitorTools.exe'))) {
            [void](New-Item -Path $runKey -Force)
            [void](New-ItemProperty -Path $runKey -Name MonitorTools -Value ('"' + (Join-Path $InstallDirectory 'app\MonitorTools.exe') + '"') -PropertyType String -Force)
        }
        else { Remove-ItemProperty -Path $runKey -Name MonitorTools -ErrorAction SilentlyContinue }

        if (Test-Path -LiteralPath (Join-Path $InstallDirectory 'app\MonitorTools.exe')) {
            $shortcutDirectory = Join-Path ([Environment]::GetFolderPath('Programs')) 'Monitor Tools'
            [void][IO.Directory]::CreateDirectory($shortcutDirectory)
            $shell = New-Object -ComObject WScript.Shell
            $shortcut = $shell.CreateShortcut((Join-Path $shortcutDirectory 'Monitor Tools.lnk'))
            $shortcut.TargetPath = Join-Path $InstallDirectory 'app\MonitorTools.exe'
            $shortcut.WorkingDirectory = $InstallDirectory
            $shortcut.Description = 'Open Monitor Tools.'
            $shortcut.Save()
        }
    }
    $installSucceeded = $true
}
catch {
    $failure = $_
    try {
        if ($TestRollbackFailure -and $appActivated) {
            # Simulates a removal that stops part way: the activated installation is left incomplete.
            Remove-Item -LiteralPath (Join-Path $InstallDirectory 'README.md') -Force
            throw 'Injected rollback failure.'
        }
        if ($appActivated -and (Test-Path -LiteralPath $InstallDirectory)) { Remove-Item -LiteralPath $InstallDirectory -Recurse -Force }
        if ($oldMoved -and (Test-Path -LiteralPath $rollbackPath) -and -not (Test-Path -LiteralPath $InstallDirectory)) {
            Move-Item -LiteralPath $rollbackPath -Destination $InstallDirectory
        }
    }
    catch {
        $rollbackFailed = $true
        throw "Installation failed: $($failure.Exception.Message) Rollback is preserved at '$rollbackPath' because restoration also failed: $($_.Exception.Message)"
    }
    if ($configurationWriteStarted -and $null -ne $previousConfig) {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $configPath))
        [IO.File]::WriteAllBytes($configPath, $previousConfig)
    }
    elseif ($configurationWriteStarted -and (Test-Path -LiteralPath $configPath)) { Remove-Item -LiteralPath $configPath -Force }
    throw $failure
}
finally {
    try {
        if (Test-Path -LiteralPath $stagePath) {
            Remove-DeploymentSibling -Path $stagePath -Parent $installParent -ExpectedPrefix ('.' + $leaf + '.stage-') -InjectFailure:$TestCleanupFailure
        }
        if ($installSucceeded -and (Test-Path -LiteralPath $rollbackPath)) {
            Remove-DeploymentSibling -Path $rollbackPath -Parent $installParent -ExpectedPrefix ('.' + $leaf + '.rollback-') -InjectFailure:$TestCleanupFailure
        }
    }
    finally {
        try {
            if ($configurationLocked) { $configurationMutex.ReleaseMutex() }
            if ($null -ne $configurationMutex) { $configurationMutex.Dispose() }
            Exit-DeploymentLock $deploymentMutex
        }
        finally {
            # Bring back the tray this setup stopped: the new one after success, the restored one after a
            # rollback. Never from a half-removed installation, and never with an elevated token.
            if ($processStopAttempted -and $trayWasRunning) {
                $elevated = if ($TestElevation -eq 'Elevated') { $true } elseif ($TestElevation -eq 'NotElevated') { $false } else { Test-MonitorToolsElevated }
                if ($rollbackFailed) {
                    Write-Warning 'Monitor Tools was not restarted because the previous installation could not be restored. Run setup again.'
                }
                elseif ($elevated) {
                    Write-Warning 'Monitor Tools was not restarted because setup is running as administrator. Start Monitor Tools from the Start menu.'
                }
                else {
                    try { Start-MonitorToolsTray -Root $InstallDirectory }
                    catch { Write-Warning "Monitor Tools could not be restarted: $($_.Exception.Message) Start it from the Start menu." }
                }
            }
        }
    }
}

Write-Host "`nMonitor Tools $((Get-Content -LiteralPath (Join-Path $InstallDirectory 'VERSION') -Raw).Trim()) installed."
Write-Host "Application: $InstallDirectory"
Write-Host "Configuration: $configPath"
Write-Host 'Setup did not physically switch the monitors. Use guided verification before relying on automatic return.'
