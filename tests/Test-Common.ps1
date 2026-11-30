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
    foreach ($invalid in @('{"schemaVersion":99,"profiles":{"a":{}}}', '{"profiles":{"a":{"left":{"brightness":101}}}}', '{"profiles":{"a":{"left":"garbage"}}}')) {
        $thrown = $false
        try { Save-MonitorToolsConfig ($invalid | ConvertFrom-Json) $path } catch { $thrown = $true }
        Assert $thrown 'Invalid configuration must fail'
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
    $diagnostic = $raw | ConvertFrom-Json
    Assert ($diagnostic.configuration.profiles.'split-desk'.'monitor-1' -eq 'displayport1') 'Anonymous profile mapping stays correlated'
    Assert (-not $diagnostic.capabilitiesRequested) 'Capabilities are opt-in'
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
