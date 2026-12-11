[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'MonitorTools.Common.ps1')
function Assert { param([bool]$Condition, [string]$Message) if (-not $Condition) { throw $Message } }
$root = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-common-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    $known = Get-MonitorToolsCompatibilityInfo -Model 'Odyssey G60SD' -CatalogPath (Join-Path $repo 'monitor-compatibility.json')
    Assert ($known.CandidateInputs['HDMI (tested G60SD variant)'] -eq '0x05') 'Catalog matches the documented model'
    $unknown = Get-MonitorToolsCompatibilityInfo -Model 'Samsung unrelated model' -CatalogPath (Join-Path $repo 'monitor-compatibility.json')
    Assert ($unknown.CandidateInputs.Count -eq 0) 'Catalog does not generalize a quirk to the entire manufacturer'
    $path = Join-Path $root 'profiles.json'
    $config = '{"schemaVersion":2,"profiles":{"split-desk":{"id-aabbccdd":"0x05","id-11223344":{"brightness":35,"volume":0}}}}' | ConvertFrom-Json
    Save-MonitorToolsConfig -Config $config -Path $path
    Assert ((Read-MonitorToolsConfig $path).profiles.'split-desk'.'id-aabbccdd' -eq '0x05') 'Schema2 input round trip'
    $original = [IO.File]::ReadAllText($path)
    $config.profiles.'split-desk'.'id-aabbccdd' = 'displayport1'
    Save-MonitorToolsConfig -Config $config -Path $path
    $backup = @(Get-ChildItem -LiteralPath $root -Filter '*.bak')
    Assert ($backup.Count -eq 1) 'Atomic save creates backup'
    Assert ([IO.File]::ReadAllText($backup[0].FullName) -ceq $original) 'Backup preserves exact original'
    foreach ($invalid in @(
        '{"schemaVersion":99,"profiles":{"a":{}}}',
        '{"schemaVersion":0,"profiles":{"a":{}}}',
        '{"schemaVersion":true,"profiles":{"a":{}}}',
        '{"schemaVersion":false,"profiles":{"a":{}}}',
        '{"schemaVersion":1.0,"profiles":{"a":{}}}',
        '{"schemaVersion":2.0,"profiles":{"a":{}}}',
        '{"schemaVersion":1.5,"profiles":{"a":{}}}',
        '{"schemaVersion":null,"profiles":{"a":{}}}',
        '{"schemaVersion":"01","profiles":{"a":{}}}',
        '{"schemaVersion":" 1 ","profiles":{"a":{}}}',
        '{"profiles":{"a":{"left":{"brightness":101}}}}',
        '{"profiles":{"a":{"left":{"brightness":"+50"}}}}',
        '{"profiles":{"a":{"left":{"brightness":"-1"}}}}',
        '{"profiles":{"a":{"left":{"brightness":"1.5"}}}}',
        '{"profiles":{"a":{"left":{"brightness":" 50 "}}}}',
        '{"profiles":{"a":{"left":{"brightness":"50\n"}}}}',
        '{"profiles":{"a":{"left":{"volume":"+10"}}}}',
        '{"profiles":{"a":{"left":{"volume":101}}}}',
        '{"profiles":{"a":{"left":"garbage"}}}',
        '{"profiles":{"a":{"left":"+15"}}}',
        '{"profiles":{"a":{"left":"0015"}}}',
        '{"profiles":{"a":{"left":" 15 "}}}',
        '{"profiles":{"a":{"left":" hdmi1 "}}}',
        '{"profiles":{"a":{"left":"15\n"}}}',
        '{"profiles":{"a":{"left":"hdmi1\n"}}}',
        '{"profiles":{"a":{"left":"256"}}}',
        '{"profiles":{"a":{"left":"0x100"}}}',
        '{"profiles":{"a":{"left":""}}}',
        '{"profiles":{"a":{"left":{"input":"+15"}}}}',
        '{"profiles":{"a":{"left":{"input":"0015"}}}}',
        '{"profiles":{"a":{"left":{"input":" 15 "}}}}',
        '{"profiles":{"a":{"left":{"input":" hdmi1 "}}}}'
    )) {
        $thrown = $false
        try { Save-MonitorToolsConfig ($invalid | ConvertFrom-Json) $path } catch { $thrown = $true }
        Assert $thrown "Invalid configuration must fail: $invalid"
    }
    foreach ($validInput in @('0', '015', '255', '0x05', '0X1b', '0XFF', 'hdmi1', 'displayport2')) {
        $validCfg = @{ schemaVersion = 2; profiles = @{ a = @{ left = @{ input = $validInput; brightness = '030'; volume = 100 } } } }
        Assert (Test-MonitorToolsConfig $validCfg) "Valid configuration should pass: $validInput"
    }
    Assert ((Read-MonitorToolsConfig $path).profiles.'split-desk'.'id-aabbccdd' -eq 'displayport1') 'Validation failures preserve config'

    # Backup retention: keep the newest 20 timestamped backups of this file and nothing else is touched.
    $pruneRoot = Join-Path $root 'prune'
    [void][IO.Directory]::CreateDirectory($pruneRoot)
    $prunePath = Join-Path $pruneRoot 'monitor-profiles.json'
    Save-MonitorToolsConfig -Config $config -Path $prunePath
    Assert (@(Get-ChildItem -LiteralPath $pruneRoot -Filter '*.bak').Count -eq 0) 'A first save creates no backup'
    $oldBackups = for ($i = 0; $i -lt 25; $i++) {
        $name = 'monitor-profiles.json.20200101-0000{0:D2}-{1}.bak' -f $i, [Guid]::NewGuid().ToString('N')
        $file = Join-Path $pruneRoot $name
        [IO.File]::WriteAllText($file, "old $i")
        $file
    }
    $decoys = @(
        'monitor-profiles.json.legacy-20200101-000000.bak',
        'monitor-profiles.json.manual.bak',
        ('other.json.20200101-000000-' + [Guid]::NewGuid().ToString('N') + '.bak'),
        ('monitor-profiles.json.20200101-000000-' + [Guid]::NewGuid().ToString('N').ToUpperInvariant() + '.bak'),
        ('xmonitor-profiles.json.20200101-000000-' + [Guid]::NewGuid().ToString('N') + '.bak'),
        ('monitor-profiles.json.20200101-000000-' + [Guid]::NewGuid().ToString('N') + '.bak.txt')
    ) | ForEach-Object { $file = Join-Path $pruneRoot $_; [IO.File]::WriteAllText($file, 'keep'); $file }
    # A backup that cannot be deleted must not fail the save.
    [IO.File]::SetAttributes($oldBackups[0], [IO.FileAttributes]::ReadOnly)
    $config.profiles.'split-desk'.'id-aabbccdd' = 'hdmi1'
    $pruneWarnings = @(Save-MonitorToolsConfig -Config $config -Path $prunePath 3>&1)
    Assert ((Read-MonitorToolsConfig $prunePath).profiles.'split-desk'.'id-aabbccdd' -eq 'hdmi1') 'A pruning failure never fails the save'
    Assert ($pruneWarnings.Count -ge 1 -and ($pruneWarnings -join ' ') -match 'old profile backup') 'A pruning failure is reported as a warning'
    $matching = @(Get-MonitorToolsConfigBackups -Path $prunePath)
    Assert ($matching.Count -eq 21) "Pruning keeps 20 backups plus the undeletable one (found $($matching.Count))"
    Assert ([IO.File]::Exists($oldBackups[0])) 'An undeletable backup remains'
    for ($i = 1; $i -le 5; $i++) { Assert (-not [IO.File]::Exists($oldBackups[$i])) "Old backup $i was pruned" }
    for ($i = 6; $i -lt 25; $i++) { Assert ([IO.File]::Exists($oldBackups[$i])) "Recent backup $i was kept" }
    Assert ([IO.File]::ReadAllText($matching[0]) -match 'displayport1') 'The newest backup holds the previous profiles'
    foreach ($decoy in $decoys) { Assert ([IO.File]::Exists($decoy)) "Pruning touched an unrelated file: $decoy" }
    # Backup names use the invariant (Gregorian) calendar whatever the current culture is.
    $previousCulture = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('th-TH')
        Assert ([DateTime]::UtcNow.ToString('yyyy') -ne [DateTime]::UtcNow.ToString('yyyy', [Globalization.CultureInfo]::InvariantCulture)) 'The th-TH culture took effect'
        $cultureRoot = Join-Path $root 'culture'
        $culturePath = Join-Path $cultureRoot 'monitor-profiles.json'
        Save-MonitorToolsConfig -Config $config -Path $culturePath
        Save-MonitorToolsConfig -Config $config -Path $culturePath
    }
    finally { [Threading.Thread]::CurrentThread.CurrentCulture = $previousCulture }
    $cultureBackup = @(Get-MonitorToolsConfigBackups -Path $culturePath)
    Assert ($cultureBackup.Count -eq 1) 'A save under th-TH creates a pattern-matched backup'
    $year = [DateTime]::UtcNow.ToString('yyyy', [Globalization.CultureInfo]::InvariantCulture)
    Assert ([IO.Path]::GetFileName($cultureBackup[0]).StartsWith("monitor-profiles.json.$year")) "Backup timestamps use the Gregorian year: $($cultureBackup[0])"

    # Sign-in entries count only when they launch this installation's tray.
    $startupRoot = 'C:\Program Data Test\Monitor Tools\app'
    Assert (Test-MonitorToolsStartupCommand -Command ('"' + $startupRoot + '\app\MonitorTools.exe"') -Root $startupRoot) 'Quoted entry for this installation'
    Assert (Test-MonitorToolsStartupCommand -Command ($startupRoot.ToUpperInvariant() + '\app\MonitorTools.exe') -Root $startupRoot) 'Unquoted, differently cased entry for this installation'
    Assert (-not (Test-MonitorToolsStartupCommand -Command '"C:\Elsewhere\app\MonitorTools.exe"' -Root $startupRoot)) 'Entry for another installation'
    Assert (-not (Test-MonitorToolsStartupCommand -Command '' -Root $startupRoot)) 'Empty entry'
    Assert (-not (Test-MonitorToolsStartupCommand -Command '"unterminated' -Root $startupRoot)) 'Malformed entry'
    [IO.File]::SetAttributes($oldBackups[0], [IO.FileAttributes]::Normal)
    Save-MonitorToolsConfig -Config $config -Path $prunePath
    Assert (@(Get-MonitorToolsConfigBackups -Path $prunePath).Count -eq 20) 'Pruning converges to exactly 20 backups'
    Assert (-not [IO.File]::Exists($oldBackups[0])) 'The formerly locked oldest backup is pruned next time'
    foreach ($decoy in $decoys) { Assert ([IO.File]::Exists($decoy)) "Pruning touched an unrelated file: $decoy" }
    [IO.File]::WriteAllText((Join-Path $root 'config-path.txt'), $path)
    Assert ((Get-MonitorToolsConfigPath -Root $root) -eq $path) 'Installed pointer resolves'
    $logs = Join-Path $root 'logs'
    [void][IO.Directory]::CreateDirectory($logs)
    [IO.File]::WriteAllText((Join-Path $logs 'keep-me.json'), '{}')
    for ($i = 0; $i -lt 103; $i++) { Write-MonitorToolsOperation -Record @{ operationId = $i; results = @() } -Directory $logs }
    Assert (@(Get-ChildItem -LiteralPath $logs -Filter 'operation-*.json').Count -eq 100) 'Operation log retention'
    Assert ([IO.File]::Exists((Join-Path $logs 'keep-me.json'))) 'Rotation preserves unrelated files'
    Write-MonitorToolsOperation -Record @{ errors = @('sEnSiTiVe-$sErIaL c:\sEnSiTiVe\dIsPlAy$pAtH') } -Directory $logs

    # Operation logs use the invariant (Gregorian) calendar under non-Gregorian cultures and continue rotating past locked files.
    $opCultureLogs = Join-Path $root 'op-culture-logs'
    $previousOpCulture = [Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('th-TH')
        Write-MonitorToolsOperation -Record @{ operationId = 'culture-op'; results = @() } -Directory $opCultureLogs
    }
    finally { [Threading.Thread]::CurrentThread.CurrentCulture = $previousOpCulture }
    $opCultureFiles = @(Get-ChildItem -LiteralPath $opCultureLogs -Filter 'operation-*.json')
    Assert ($opCultureFiles.Count -eq 1) 'Operation log created under th-TH'
    $invariantYear = [DateTime]::UtcNow.ToString('yyyy', [Globalization.CultureInfo]::InvariantCulture)
    Assert ($opCultureFiles[0].Name -match '^operation-\d{8}T\d{13}-[0-9a-f]{32}\.json$') 'Operation log name matches rotation pattern'
    Assert ($opCultureFiles[0].Name.StartsWith("operation-$invariantYear")) "Operation log timestamp uses Gregorian year: $($opCultureFiles[0].Name)"

    $opLockedLogs = Join-Path $root 'op-locked-logs'
    [void][IO.Directory]::CreateDirectory($opLockedLogs)
    $oldOpLogs = for ($i = 0; $i -lt 104; $i++) {
        $opName = 'operation-20200101T0000000000{0:D3}-{1}.json' -f $i, [Guid]::NewGuid().ToString('N')
        $opFile = Join-Path $opLockedLogs $opName
        [IO.File]::WriteAllText($opFile, '{}')
        $opFile
    }
    $lockedStream = [IO.File]::Open($oldOpLogs[2], [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $opWarnings = @(Write-MonitorToolsOperation -Record @{ operationId = 'locked-rotate'; results = @() } -Directory $opLockedLogs 3>&1)
        Assert ($opWarnings.Count -ge 1 -and ($opWarnings -join ' ') -match 'old operation log') 'Locked operation log rotation failure emits a warning'
        Assert ([IO.File]::Exists($oldOpLogs[2])) 'Locked operation log remains in place'
        foreach ($deletedIdx in @(0, 1, 3, 4)) {
            Assert (-not [IO.File]::Exists($oldOpLogs[$deletedIdx])) "Operation log rotation continues past locked file (index $deletedIdx deleted)"
        }
        Assert (@(Get-ChildItem -LiteralPath $opLockedLogs -Filter 'operation-*.json').Count -eq 101) 'Operation log rotation retains 100 plus locked file'
    }
    finally { $lockedStream.Dispose() }
    Write-MonitorToolsOperation -Record @{ operationId = 'locked-cleanup'; results = @() } -Directory $opLockedLogs
    Assert (@(Get-ChildItem -LiteralPath $opLockedLogs -Filter 'operation-*.json').Count -eq 100) 'Operation log rotation converges once lock is released'
    Assert (-not [IO.File]::Exists($oldOpLogs[2])) 'Formerly locked operation log is pruned on subsequent write'

    # Synthetic compiled-worker list operation log with topology LUIDs and a disconnected monitor serial in error text.
    Write-MonitorToolsOperation -Record @{
        OperationId = 'op-compiled-list-1'
        Command = 'list'
        Engine = 'compiled-worker'
        ConfigPath = 'C:\Users\Alice\AppData\Local\Monitor Tools\data\monitor-profiles.json'
        Succeeded = $false
        Errors = @('Disconnected-Serial-777 failed on adapter 0x0001a2b3:0x00000000 -> 0x0001a2b3:0x00000001 for id-99887766')
        Results = @(
            @{
                Index = 2
                StableId = 'id-99887766'
                Model = 'Disconnected Display'
                Serial = 'Disconnected-Serial-777'
                DevicePath = '\\?\DISPLAY#DISCONN#999'
                DisplayDevice = '\\.\DISPLAY9'
                Topology = @{
                    DisplayDevice = '\\.\DISPLAY9'
                    SourceAdapterLuid = '0x0001a2b3:0x00000000'
                    TargetAdapterLuid = '0x0001a2b3:0x00000001'
                    MonitorDevicePath = '\\?\DISPLAY#DISCONN#999'
                    SourceAdapterDevicePath = '\\?\PCI#VEN_10DE#SRC'
                    TargetAdapterDevicePath = '\\?\PCI#VEN_10DE#TGT'
                }
            }
        )
    } -Directory $logs

    Copy-Item -LiteralPath (Join-Path $repo 'Export-Diagnostics.ps1') -Destination $root
    Copy-Item -LiteralPath (Join-Path $repo 'MonitorTools.Common.ps1') -Destination $root
    @'
param([switch]$List, [switch]$PassThru, [switch]$IncludeCapabilities)
[pscustomobject]@{ StableId = 'id-aabbccdd'; Model = 'Test Display'; Serial = 'Sensitive-$Serial'; DevicePath = 'C:\Sensitive\Display$Path'; Capabilities = if ($IncludeCapabilities) { 'vcp(60(05 0F))' } else { $null } }
'@ | Set-Content -LiteralPath (Join-Path $root 'Switch-MonitorInput.ps1')
    $report = Join-Path $root 'report.json'
    & (Join-Path $root 'Export-Diagnostics.ps1') -OutputPath $report -LogDirectory $logs | Out-Null
    $raw = [IO.File]::ReadAllText($report)
    Assert ($raw.IndexOf('sensitive-$serial', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        $raw.IndexOf('c:\sensitive\display$path', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        -not $raw.Contains('id-aabbccdd')) 'Export redacts differently-cased literal device identifiers'
    Assert (-not $raw.Contains('SourceAdapterLuid') -and
        -not $raw.Contains('TargetAdapterLuid') -and
        -not $raw.Contains('SourceAdapterDevicePath') -and
        -not $raw.Contains('TargetAdapterDevicePath') -and
        -not $raw.Contains('MonitorDevicePath') -and
        $raw.IndexOf('0x0001a2b3:0x00000000', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        $raw.IndexOf('0x0001a2b3:0x00000001', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        $raw.IndexOf('Disconnected-Serial-777', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        $raw.IndexOf('\\?\DISPLAY#DISCONN#999', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        $raw.IndexOf('C:\Users\Alice', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        -not $raw.Contains('id-99887766')) 'Export strips topology LUIDs/paths and redacts disconnected serials from compiled-worker logs'
    $diagnostic = $raw | ConvertFrom-Json
    Assert ($diagnostic.configuration.profiles.'split-desk'.'monitor-1' -eq 'displayport1') 'Anonymous profile mapping stays correlated'
    Assert (-not $diagnostic.capabilitiesRequested) 'Capabilities are opt-in'
    $compiledOp = @($diagnostic.recentOperations | Where-Object { (Get-MonitorToolsProperty $_ 'OperationId') -eq 'op-compiled-list-1' })[0]
    Assert ($null -ne $compiledOp -and @($compiledOp.Errors)[0] -match '^\[redacted\] failed on adapter \[redacted\] -> \[redacted\] for monitor-\d+$') 'Compiled-worker operation error text has serial, LUIDs, and monitor ID scrubbed'

    # Disconnected monitor metadata in configuration.monitors (plus empty hotkeys object) also redacts free text without StrictMode errors.
    $diagConfigPath = Join-Path $root 'profiles-disconnected.json'
    '{"schemaVersion":2,"hotkeys":{},"monitors":{"id-77665544":{"model":"Offline Display","serial":"Offline-Config-Serial-888","devicePath":"\\\\?\\DISPLAY#OFFLINE#1"}},"profiles":{"split-desk":{"id-aabbccdd":"displayport1"}}}' | Set-Content -LiteralPath $diagConfigPath
    $diagLogs = Join-Path $root 'diag-offline-logs'
    Write-MonitorToolsOperation -Record @{ errors = @('Offline-Config-Serial-888 did not respond on \\?\DISPLAY#OFFLINE#1') } -Directory $diagLogs
    $offlineReport = Join-Path $root 'report-offline.json'
    & (Join-Path $root 'Export-Diagnostics.ps1') -OutputPath $offlineReport -ConfigPath $diagConfigPath -LogDirectory $diagLogs | Out-Null
    $offlineRaw = [IO.File]::ReadAllText($offlineReport)
    Assert ($offlineRaw.IndexOf('Offline-Config-Serial-888', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        $offlineRaw.IndexOf('DISPLAY#OFFLINE#1', [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
        -not $offlineRaw.Contains('id-77665544')) 'Export redacts disconnected monitor secrets from configuration.monitors'

    & (Join-Path $root 'Export-Diagnostics.ps1') -OutputPath $report -LogDirectory $logs -IncludeCapabilities -IncludeIdentifiers | Out-Null
    $raw = [IO.File]::ReadAllText($report)
    Assert ($raw.Contains('Sensitive-$Serial') -and $raw.Contains('vcp(60')) 'Explicit diagnostics includes requested hardware detail'
    Write-Output 'PASS: shared configuration, atomic backups, backup retention, schema validation, log retention, and diagnostics privacy'
}
finally {
    $resolved = [IO.Path]::GetFullPath($root)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notmatch '^monitor-tools-common-[a-f0-9]{32}$') { throw 'Unexpected test cleanup path.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
