# Shared configuration and diagnostics helpers. Dot-sourcing never touches hardware.
Set-StrictMode -Version Latest

function Get-MonitorToolsProperty {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Get-MonitorToolsConfigPath {
    param([string]$Root = $PSScriptRoot)
    $pointer = Join-Path $Root 'config-path.txt'
    if (Test-Path -LiteralPath $pointer -PathType Leaf) {
        $path = [IO.File]::ReadAllText($pointer).Trim()
        if (-not [IO.Path]::IsPathRooted($path)) { throw 'The installed configuration path must be absolute. Run Repair.' }
        return [IO.Path]::GetFullPath($path)
    }
    return Join-Path $Root 'monitor-profiles.json'
}

function Stop-MonitorToolsProcesses {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory = $true)][string]$Root)
    # Stop the tray first so it cannot create another worker during deployment.
    foreach ($name in @('MonitorTools', 'MonitorTools.Worker')) {
        $expected = [IO.Path]::GetFullPath((Join-Path $Root "app\$name.exe"))
        foreach ($process in @(Get-Process -Name $name -ErrorAction SilentlyContinue)) {
            $matchesPath = $false
            try { $matchesPath = [IO.Path]::GetFullPath($process.Path).Equals($expected, [StringComparison]::OrdinalIgnoreCase) }
            catch { }
            if ($matchesPath -and $PSCmdlet.ShouldProcess($expected, 'Stop running application process')) {
                try {
                    if (-not $process.HasExited) {
                        try { $process.Kill() }
                        catch {
                            # A process can exit normally after enumeration but before Kill. Suppress only
                            # that verified race; access-denied and other termination failures must block deployment.
                            $exitedDuringKill = $false
                            try { $exitedDuringKill = $process.HasExited } catch { }
                            if (-not $exitedDuringKill) { throw }
                        }
                    }
                    if (-not $process.WaitForExit(5000)) { throw "Process $($process.Id) did not stop. Close Monitor Tools and try again." }
                }
                finally { $process.Dispose() }
            }
            else { $process.Dispose() }
        }
    }
}

function Test-MonitorToolsTrayRunning {
    param([Parameter(Mandatory = $true)][string]$Root)
    # Read-only: reports whether the tray from exactly this installation is running.
    $expected = [IO.Path]::GetFullPath((Join-Path $Root 'app\MonitorTools.exe'))
    $running = $false
    foreach ($process in @(Get-Process -Name 'MonitorTools' -ErrorAction SilentlyContinue)) {
        try {
            if (-not $running) {
                try { $running = [IO.Path]::GetFullPath($process.Path).Equals($expected, [StringComparison]::OrdinalIgnoreCase) }
                catch { }
            }
        }
        finally { $process.Dispose() }
    }
    return $running
}

function Start-MonitorToolsTray {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory = $true)][string]$Root)
    $tray = [IO.Path]::GetFullPath((Join-Path $Root 'app\MonitorTools.exe'))
    if (-not [IO.File]::Exists($tray)) { throw "The Monitor Tools tray is not installed at '$tray'." }
    if ($PSCmdlet.ShouldProcess($tray, 'Start application process')) {
        # Shell execution does not inherit this process's redirected output handles, so a caller
        # that waits for setup output is not held open by the long-running tray. The tray is
        # single-instance; a duplicate launch exits immediately.
        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = $tray
        $start.WorkingDirectory = [IO.Path]::GetFullPath($Root)
        $start.UseShellExecute = $true
        $process = [Diagnostics.Process]::Start($start)
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Test-MonitorToolsElevated {
    # True only for an elevated token; a filtered administrator token under UAC is not elevated.
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { return ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    finally { $identity.Dispose() }
}

function Test-MonitorToolsStartupCommand {
    param([string]$Command, [Parameter(Mandatory = $true)][string]$Root)
    # The sign-in entry counts as this installation's only when it launches this installation's tray.
    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }
    try {
        $target = $Command.Trim()
        if ($target.StartsWith('"')) {
            $end = $target.IndexOf('"', 1)
            if ($end -lt 0) { return $false }
            $target = $target.Substring(1, $end - 1)
        }
        $expected = [IO.Path]::GetFullPath((Join-Path $Root 'app\MonitorTools.exe'))
        return [IO.Path]::GetFullPath($target).Equals($expected, [StringComparison]::OrdinalIgnoreCase)
    }
    catch { return $false }
}

function Resolve-MonitorToolsConfigLocation {
    param([Parameter(Mandatory = $true)][string]$InstallDirectory, [Parameter(Mandatory = $true)][string]$DefaultInstallDirectory)
    # The single precedence used by setup (mirrored in installer\Setup.cs ResolveExistingConfig):
    # an absolute pointer naming an existing file, else the data file; then, if that file is missing,
    # the legacy file in the application folder.
    $install = [IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')
    $default = [IO.Path]::GetFullPath($DefaultInstallDirectory).TrimEnd('\')
    $dataDirectory = if ($install.Equals($default, [StringComparison]::OrdinalIgnoreCase)) {
        Join-Path ([IO.Path]::GetDirectoryName($install)) 'data'
    }
    else { "$install.data" }
    $configPath = Join-Path $dataDirectory 'monitor-profiles.json'
    $pointer = Join-Path $install 'config-path.txt'
    if ([IO.File]::Exists($pointer)) {
        try {
            $value = [IO.File]::ReadAllText($pointer).Trim()
            if ([IO.Path]::IsPathRooted($value)) {
                $pointed = [IO.Path]::GetFullPath($value)
                if ([IO.File]::Exists($pointed)) {
                    $configPath = $pointed
                    $dataDirectory = [IO.Path]::GetDirectoryName($pointed)
                }
            }
        }
        catch { }
    }
    $legacyPath = Join-Path $install 'monitor-profiles.json'
    $existing = if ([IO.File]::Exists($configPath)) { $configPath } elseif ([IO.File]::Exists($legacyPath)) { $legacyPath } else { $null }
    return [pscustomobject]@{
        DataDirectory = $dataDirectory
        ConfigPath = $configPath
        LegacyConfigPath = $legacyPath
        ExistingConfigPath = $existing
        ObservedConfigPath = if ($null -ne $existing) { $existing } else { $configPath }
    }
}

function Get-MonitorToolsFileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose(); $stream.Dispose() }
}

function Test-MonitorToolsInstallationIntact {
    param([Parameter(Mandatory = $true)][string]$Root)
    # The Repair check: a Monitor Tools manifest whose every listed file is present with its hash.
    try {
        $manifestPath = Join-Path $Root 'install-manifest.json'
        if (-not [IO.File]::Exists($manifestPath)) { return $false }
        $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        if ([string](Get-MonitorToolsProperty $manifest 'product') -ne 'Monitor Tools') { return $false }
        $rootPrefix = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
        foreach ($entry in @(Get-MonitorToolsProperty $manifest 'files' @())) {
            $path = [IO.Path]::GetFullPath((Join-Path $Root ([string](Get-MonitorToolsProperty $entry 'path' ''))))
            if (-not $path.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase) -or -not [IO.File]::Exists($path)) { return $false }
            if (-not (Get-MonitorToolsFileSha256 -Path $path).Equals([string](Get-MonitorToolsProperty $entry 'sha256' ''), [StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Assert-MonitorToolsSafeSiblingPath {
    param([string]$Candidate, [string]$Parent, [string]$ExpectedPrefix)
    $resolvedCandidate = [IO.Path]::GetFullPath($Candidate)
    $resolvedParent = [IO.Path]::GetFullPath($Parent).TrimEnd('\') + '\'
    if (-not $resolvedCandidate.StartsWith($resolvedParent, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path -Leaf $resolvedCandidate) -notlike "$ExpectedPrefix*") {
        throw "Refusing to modify unexpected staging path '$resolvedCandidate'."
    }
}

function Test-MonitorToolsContainsReparsePoint {
    param([string]$Path)
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $true }
    $found = Get-ChildItem -LiteralPath $Path -Force -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1
    return ($null -ne $found)
}

function Get-MonitorToolsDeploymentSiblings {
    param([Parameter(Mandatory = $true)][string]$InstallDirectory, [ValidateSet('stage', 'rollback')][string]$Kind)
    $install = [IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')
    $parent = [IO.Path]::GetDirectoryName($install)
    if ([string]::IsNullOrEmpty($parent) -or -not [IO.Directory]::Exists($parent)) { return }
    $pattern = '^' + [regex]::Escape('.' + [IO.Path]::GetFileName($install) + '.' + $Kind + '-') + '[0-9a-f]{32}$'
    Get-ChildItem -LiteralPath $parent -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $pattern }
}

function Get-MonitorToolsSiblingInfo {
    param([Parameter(Mandatory = $true)][IO.DirectoryInfo]$Directory, [Parameter(Mandatory = $true)][string]$InstallDirectory)
    # Owner: 'none' (no manifest yet: an incomplete stage), 'ours' (a Monitor Tools manifest naming this
    # install directory), or 'foreign' (anything else, including an unreadable or invalid manifest).
    $info = [pscustomobject]@{ Directory = $Directory; Owner = 'foreign'; Time = $Directory.LastWriteTimeUtc }
    $manifestPath = Join-Path $Directory.FullName 'install-manifest.json'
    if (-not [IO.File]::Exists($manifestPath)) { $info.Owner = 'none'; return $info }
    try {
        $manifest = [IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
        if ([string](Get-MonitorToolsProperty $manifest 'product') -ne 'Monitor Tools') { return $info }
        $owner = [string](Get-MonitorToolsProperty $manifest 'installDirectory' '')
        if ([string]::IsNullOrWhiteSpace($owner)) { return $info }
        $expected = [IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')
        if (-not [IO.Path]::GetFullPath($owner).TrimEnd('\').Equals($expected, [StringComparison]::OrdinalIgnoreCase)) { return $info }
        $installedAt = Get-MonitorToolsProperty $manifest 'installedAtUtc'
        if ($installedAt -is [DateTime]) { $info.Time = $installedAt.ToUniversalTime() }
        elseif ($null -ne $installedAt) {
            $parsed = [DateTime]::MinValue
            if ([DateTime]::TryParse([string]$installedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
                $info.Time = $parsed.ToUniversalTime()
            }
        }
        $info.Owner = 'ours'
    }
    catch { $info.Owner = 'foreign' }
    return $info
}

function Remove-MonitorToolsDeploymentSiblings {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param([Parameter(Mandatory = $true)][string]$InstallDirectory, [switch]$IncludeRollbacks)
    # Removes leftover stage (and, when requested, rollback) folders that belong to this install
    # directory. Folders whose manifest is unreadable or names another directory are left alone.
    $install = [IO.Path]::GetFullPath($InstallDirectory).TrimEnd('\')
    $parent = [IO.Path]::GetDirectoryName($install)
    $leaf = [IO.Path]::GetFileName($install)
    $kept = New-Object System.Collections.Generic.List[string]
    $kinds = if ($IncludeRollbacks) { @('stage', 'rollback') } else { @('stage') }
    foreach ($kind in $kinds) {
        foreach ($sibling in @(Get-MonitorToolsDeploymentSiblings -InstallDirectory $install -Kind $kind)) {
            if ((Get-MonitorToolsSiblingInfo -Directory $sibling -InstallDirectory $install).Owner -eq 'foreign') {
                $kept.Add($sibling.FullName)
                continue
            }
            if (-not $PSCmdlet.ShouldProcess($sibling.FullName, 'Remove leftover setup folder')) { continue }
            try {
                Assert-MonitorToolsSafeSiblingPath $sibling.FullName $parent ('.' + $leaf + '.' + $kind + '-')
                if (Test-MonitorToolsContainsReparsePoint -Path $sibling.FullName) { throw 'It contains a reparse point.' }
                Remove-Item -LiteralPath $sibling.FullName -Recurse -Force
            }
            catch { Write-Warning "Could not remove leftover setup folder '$($sibling.FullName)': $($_.Exception.Message)" }
        }
    }
    if ($kept.Count -gt 0) {
        Write-Warning "Setup folders that do not belong to '$install' were left in place: $($kept -join ', ')"
    }
}

function Get-MonitorToolsConfigBackupPattern {
    param([Parameter(Mandatory = $true)][string]$Path)
    # Shared contract with the compiled saver: <config name>.<yyyyMMdd-HHmmss>-<32 lowercase hex>.bak
    return '^' + [regex]::Escape([IO.Path]::GetFileName($Path)) + '\.\d{8}-\d{6}-[0-9a-f]{32}\.bak$'
}

function Get-MonitorToolsConfigBackups {
    param([Parameter(Mandatory = $true)][string]$Path)
    # Writes matching backup paths, newest first (ordinal name order). Never matches other files.
    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = [IO.Path]::GetDirectoryName($fullPath)
    if (-not [IO.Directory]::Exists($directory)) { return }
    $pattern = Get-MonitorToolsConfigBackupPattern -Path $fullPath
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($file in [IO.Directory]::GetFiles($directory)) {
        $name = [IO.Path]::GetFileName($file)
        if ([regex]::IsMatch($name, $pattern)) { $names.Add($name) }
    }
    $sorted = $names.ToArray()
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    [Array]::Reverse($sorted)
    foreach ($name in $sorted) { Join-Path $directory $name }
}

function Remove-MonitorToolsOldConfigBackups {
    param([Parameter(Mandatory = $true)][string]$Path, [int]$Keep = 20)
    # Best effort: a pruning failure never fails the save that called it.
    try {
        $backups = @(Get-MonitorToolsConfigBackups -Path $Path)
        for ($i = $Keep; $i -lt $backups.Count; $i++) {
            try { [IO.File]::Delete($backups[$i]) }
            catch { Write-Warning "Could not remove old profile backup '$($backups[$i])': $($_.Exception.Message)" }
        }
    }
    catch { Write-Warning "Could not prune old profile backups: $($_.Exception.Message)" }
}

function Get-MonitorToolsCompatibilityInfo {
    param([string]$Model, [string]$CatalogPath = (Join-Path $PSScriptRoot 'monitor-compatibility.json'))
    $candidates = [ordered]@{}
    $notes = @()
    if (-not [IO.File]::Exists($CatalogPath) -or [string]::IsNullOrWhiteSpace($Model)) {
        return [pscustomobject]@{ CandidateInputs = $candidates; CompatibilityNotes = $notes; CatalogVersion = $null }
    }
    $catalog = [IO.File]::ReadAllText($CatalogPath) | ConvertFrom-Json
    if ((Get-MonitorToolsProperty $catalog 'schemaVersion') -ne 1) { throw 'Unsupported compatibility catalog version.' }
    foreach ($entry in $catalog.models) {
        $matchesModel = $false
        foreach ($pattern in $entry.modelPatterns) {
            if ($Model.IndexOf([string]$pattern, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $matchesModel = $true; break }
        }
        if (-not $matchesModel) { continue }
        foreach ($candidate in $entry.candidateInputs.PSObject.Properties) { $candidates[$candidate.Name] = [string]$candidate.Value }
        $notes += [string]$entry.evidence
        $notes += @($entry.limitations)
    }
    return [pscustomobject]@{ CandidateInputs = $candidates; CompatibilityNotes = $notes; CatalogVersion = $catalog.catalogVersion }
}

function Test-MonitorToolsConfig {
    param([Parameter(Mandatory = $true)]$Config)
    # Inspect schemaVersion before JSON round-tripping so PowerShell 5.1 does not collapse 1.0 to 1,
    # and check runtime types strictly so -notin cannot coerce $true or floating-point values.
    $hasVersion = $false
    $version = $null
    if ($Config -is [System.Collections.IDictionary]) {
        foreach ($key in $Config.Keys) {
            if ([string]::Equals([string]$key, 'schemaVersion', [StringComparison]::OrdinalIgnoreCase)) {
                $hasVersion = $true
                $version = $Config[$key]
                break
            }
        }
    }
    elseif ($null -ne $Config.PSObject.Properties['schemaVersion']) {
        $hasVersion = $true
        $version = $Config.PSObject.Properties['schemaVersion'].Value
    }
    if ($hasVersion) {
        $isInteger = $version -is [byte] -or $version -is [sbyte] -or $version -is [int16] -or $version -is [uint16] -or
            $version -is [int32] -or $version -is [uint32] -or $version -is [int64] -or $version -is [uint64]
        $validVersion = ($isInteger -and ($version -eq 1 -or $version -eq 2)) -or
            ($version -is [string] -and ($version -ceq '1' -or $version -ceq '2'))
        if (-not $validVersion) { throw "Unsupported configuration schema version '$version'. Upgrade Monitor Tools before editing this file." }
    }
    # Normalize dictionaries and PSCustomObjects without changing the caller's object.
    $value = $Config | ConvertTo-Json -Depth 30 | ConvertFrom-Json
    $profiles = Get-MonitorToolsProperty $value 'profiles'
    if ($null -eq $profiles -or $profiles -isnot [pscustomobject]) { throw "Configuration requires a 'profiles' object." }
    $names = @($profiles.PSObject.Properties)
    if ($names.Count -eq 0) { throw 'Configuration must contain at least one profile.' }
    foreach ($profile in $names) {
        if ($profile.Name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$') { throw "Invalid profile name '$($profile.Name)'. Use 1-64 letters, digits, hyphens, or underscores." }
        if ($profile.Value -isnot [pscustomobject]) { throw "Profile '$($profile.Name)' must contain monitor assignments." }
        foreach ($assignment in $profile.Value.PSObject.Properties) {
            if ($assignment.Name -notmatch '^[\w-]+$') { throw "Invalid monitor key '$($assignment.Name)'." }
            $setting = $assignment.Value
            if ($setting -is [string] -or $setting -is [ValueType]) {
                $inputs = @([string]$setting)
            }
            elseif ($setting -is [pscustomobject]) {
                $inputs = @()
                $fields = @($setting.PSObject.Properties)
                if ($fields.Count -eq 0) { throw 'A scene assignment must contain input, brightness, or volume.' }
                foreach ($field in $fields) {
                    switch ($field.Name) {
                        'input' { $inputs += [string]$field.Value }
                        { $_ -in @('brightness', 'volume') } {
                            $number = 0
                            if (-not [int]::TryParse([string]$field.Value, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or $number -lt 0 -or $number -gt 100) {
                                throw "$($field.Name) must be an integer percentage from 0 to 100."
                            }
                        }
                        default { throw "Unknown scene setting '$($field.Name)'." }
                    }
                }
            }
            else { throw "Invalid assignment for '$($assignment.Name)'." }
            foreach ($inputValue in $inputs) {
                $inputNumber = 0
                $validNumber = ($inputValue -match '\A[0-9]{1,3}\z') -and
                    [int]::TryParse($inputValue, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$inputNumber) -and
                    $inputNumber -ge 0 -and $inputNumber -le 255
                if (-not $validNumber -and $inputValue -notmatch '\A(?:0[xX][0-9a-fA-F]{1,2}|vga1|dvi[12]|dp[12]|displayport[12]?|hdmi[12]?)\z') {
                    throw "Unknown input source '$inputValue'."
                }
            }
        }
    }
    return $true
}

function Read-MonitorToolsConfig {
    param([string]$Path = (Get-MonitorToolsConfigPath))
    $config = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    [void](Test-MonitorToolsConfig $config)
    return $config
}

function Save-MonitorToolsConfig {
    param([Parameter(Mandatory = $true)]$Config, [Parameter(Mandatory = $true)][string]$Path)
    [void](Test-MonitorToolsConfig $Config)
    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = [IO.Path]::GetDirectoryName($fullPath)
    [void][IO.Directory]::CreateDirectory($directory)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { $key = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($fullPath.ToUpperInvariant()))).Replace('-', '') }
    finally { $hash.Dispose() }
    $mutex = [Threading.Mutex]::new($false, ('Local\MonitorTools.Config.' + $key))
    $locked = $false
    $staged = Join-Path $directory ('.profiles-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        try { $locked = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Another process is saving profiles. Try again.' }
        [IO.File]::WriteAllText($staged, ($Config | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($fullPath)) {
            # Invariant culture: a culture with a non-Gregorian calendar would break name-order pruning.
            $backup = $fullPath + '.' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture) + '-' + [Guid]::NewGuid().ToString('N') + '.bak'
            [IO.File]::Replace($staged, $fullPath, $backup)
            # Still under the configuration mutex: keep only the newest 20 timestamped backups.
            Remove-MonitorToolsOldConfigBackups -Path $fullPath -Keep 20
        }
        else { [IO.File]::Move($staged, $fullPath) }
    }
    finally {
        if ([IO.File]::Exists($staged)) { [IO.File]::Delete($staged) }
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-MonitorToolsLogDirectory {
    if (-not [string]::IsNullOrWhiteSpace($env:MONITOR_TOOLS_LOG_DIRECTORY)) { return $env:MONITOR_TOOLS_LOG_DIRECTORY }
    return Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Monitor Tools\logs'
}

function Write-MonitorToolsOperation {
    param([Parameter(Mandatory = $true)]$Record, [string]$Directory = (Get-MonitorToolsLogDirectory))
    try {
        [void][IO.Directory]::CreateDirectory($Directory)
        $name = 'operation-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffffff', [Globalization.CultureInfo]::InvariantCulture) + '-' + [Guid]::NewGuid().ToString('N') + '.json'
        $path = Join-Path $Directory $name
        [IO.File]::WriteAllText($path, ($Record | ConvertTo-Json -Depth 30), [Text.UTF8Encoding]::new($false))
        # Only rotate our own records, retaining the newest 100 and at most 30 days.
        $records = @(Get-ChildItem -LiteralPath $Directory -Filter 'operation-*.json' -File |
            Where-Object { $_.Name -match '^operation-\d{8}T\d{13}-[0-9a-f]{32}\.json$' } |
            Sort-Object Name -Descending)
        for ($i = 0; $i -lt $records.Count; $i++) {
            if ($i -ge 100 -or $records[$i].LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-30)) {
                try { [IO.File]::Delete($records[$i].FullName) }
                catch { Write-Warning "Could not remove old operation log '$($records[$i].FullName)': $($_.Exception.Message)" }
            }
        }
    }
    catch { Write-Warning "Could not save operation details: $($_.Exception.Message)" }
}
