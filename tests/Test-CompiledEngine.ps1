[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$compiler = @(
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
    (Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $compiler) { throw 'The .NET Framework C# compiler is required.' }

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-compiled-engine-' + [Guid]::NewGuid().ToString('N'))
$resolved = [IO.Path]::GetFullPath($testRoot)
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
if (-not $resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
    (Split-Path -Leaf $resolved) -notmatch '^monitor-tools-compiled-engine-[a-f0-9]{32}$') {
    throw 'Unexpected compiled engine test path.'
}

try {
    [void][IO.Directory]::CreateDirectory($resolved)
    $executable = Join-Path $resolved 'EngineWorkerTests.exe'
    $engineSources = @(
        (Join-Path $root 'engine\NativeMethods.cs'),
        (Join-Path $root 'engine\DisplayTopology.cs'),
        (Join-Path $root 'engine\WorkerConfiguration.cs'),
        (Join-Path $root 'engine\MonitorEngine.cs')
    )
    $sources = $engineSources + @((Join-Path $PSScriptRoot 'EngineWorkerTests.cs'))
    & $compiler /nologo /target:exe /optimize+ /main:EngineWorkerTests "/out:$executable" `
        /reference:System.Web.Extensions.dll /reference:System.Configuration.dll $sources
    if ($LASTEXITCODE -ne 0) { throw 'Compiled engine test compilation failed.' }

    # Compile a small parity harness DLL in temp so PowerShell can cross-check MonitorEngine and
    # WorkerConfiguration directly against Switch-MonitorInput.ps1 and MonitorTools.Common.ps1.
    $harnessSourcePath = Join-Path $resolved 'ParityHarness.cs'
    $harnessDll = Join-Path $resolved 'ParityHarness.dll'
    $harnessSource = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Web.Script.Serialization;
using MonitorTools.Engine;

public sealed class ParityHarness
{
    public sealed class MonitorSpec
    {
        public int Index;
        public string StableId;
        public string IdentityStatus;
        public string Serial;
        public string Model;
        public int Left;
        public long Handle;
        public uint BrightnessMax;
        public uint VolumeMax;
    }

    public sealed class RunOutcome
    {
        public bool Success;
        public string Error;
        public int VcpReads;
        public string[] Writes;
        public string[] ResultStableIds;
    }

    private sealed class ParityBackend : IMonitorBackend
    {
        private readonly List<MonitorRecord> monitors = new List<MonitorRecord>();
        private readonly Dictionary<string, uint> maxima = new Dictionary<string, uint>();
        internal int VcpReads;
        internal readonly List<string> Writes = new List<string>();

        internal ParityBackend(IEnumerable<MonitorSpec> specs)
        {
            foreach (MonitorSpec spec in specs)
            {
                MonitorRecord record = new MonitorRecord {
                    Index = spec.Index,
                    StableId = spec.StableId,
                    IdentityStatus = spec.IdentityStatus ?? "edid-serial",
                    Serial = spec.Serial,
                    Model = spec.Model,
                    DevicePath = "path-" + spec.Index,
                    DisplayDevice = @"\\.\DISPLAY" + spec.Index,
                    Description = "Parity Monitor " + spec.Index,
                    MonitorLeft = spec.Left,
                    MonitorTop = 0,
                    MonitorRight = spec.Left + 1920,
                    MonitorBottom = 1080,
                    Handle = new IntPtr(spec.Handle),
                    AdvertisedInputs = new string[0]
                };
                monitors.Add(record);
                if (spec.BrightnessMax > 0) maxima[spec.Handle + ":16"] = spec.BrightnessMax;
                if (spec.VolumeMax > 0) maxima[spec.Handle + ":98"] = spec.VolumeMax;
            }
        }

        public IList<MonitorRecord> Enumerate(bool includeCapabilities, bool includeCurrentInput)
        {
            List<MonitorRecord> copy = new List<MonitorRecord>();
            foreach (MonitorRecord item in monitors)
            {
                copy.Add(new MonitorRecord {
                    Index = item.Index,
                    Position = item.Position,
                    StableId = item.StableId,
                    IdentityStatus = item.IdentityStatus,
                    Manufacturer = item.Manufacturer,
                    ProductCode = item.ProductCode,
                    Model = item.Model,
                    Serial = item.Serial,
                    DevicePath = item.DevicePath,
                    DisplayDevice = item.DisplayDevice,
                    Description = item.Description,
                    MonitorLeft = item.MonitorLeft,
                    MonitorTop = item.MonitorTop,
                    MonitorRight = item.MonitorRight,
                    MonitorBottom = item.MonitorBottom,
                    Handle = item.Handle,
                    Capabilities = item.Capabilities,
                    AdvertisedInputs = item.AdvertisedInputs
                });
            }
            return copy;
        }

        public bool TryGetVcp(IntPtr handle, byte code, out uint current, out uint maximum)
        {
            VcpReads++;
            uint max;
            if (maxima.TryGetValue(handle.ToInt64() + ":" + code, out max))
            {
                current = 0;
                maximum = max;
                return true;
            }
            current = 0;
            maximum = 0;
            return false;
        }

        public bool TrySetVcp(IntPtr handle, byte code, uint value, out int nativeError)
        {
            Writes.Add(handle.ToInt64() + ":" + code + ":" + value);
            nativeError = 0;
            return true;
        }

        public void Destroy(IntPtr handle) { }
    }

    public static RunOutcome RunProfile(MonitorSpec[] specs, string configPath, string profileName, string monitorId)
    {
        ParityBackend backend = new ParityBackend(specs);
        MonitorEngine engine = new MonitorEngine(backend, delegate(int ms) { });
        Dictionary<string, object> request = new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase);
        request["action"] = "profile";
        request["profile"] = profileName;
        if (!string.IsNullOrEmpty(monitorId)) request["monitorId"] = monitorId;

        string raw = engine.Execute(request, configPath);
        JavaScriptSerializer serializer = new JavaScriptSerializer();
        Dictionary<string, object> response = serializer.Deserialize<Dictionary<string, object>>(raw);
        List<string> stableIds = new List<string>();
        object resultsObj;
        if (response.TryGetValue("Results", out resultsObj) && resultsObj is IEnumerable)
        {
            foreach (object item in (IEnumerable)resultsObj)
            {
                Dictionary<string, object> row = item as Dictionary<string, object>;
                if (row != null && row.ContainsKey("StableId")) stableIds.Add(Convert.ToString(row["StableId"]));
            }
        }
        return new RunOutcome {
            Success = response.ContainsKey("Success") && Convert.ToBoolean(response["Success"]),
            Error = response.ContainsKey("Error") ? Convert.ToString(response["Error"]) : null,
            VcpReads = backend.VcpReads,
            Writes = backend.Writes.ToArray(),
            ResultStableIds = stableIds.ToArray()
        };
    }
}
'@
    [IO.File]::WriteAllText($harnessSourcePath, $harnessSource, (New-Object Text.UTF8Encoding($false)))
    & $compiler /nologo /target:library /optimize+ "/out:$harnessDll" `
        /reference:System.Web.Extensions.dll /reference:System.Configuration.dll ($engineSources + @($harnessSourcePath))
    if ($LASTEXITCODE -ne 0) { throw 'Parity harness compilation failed.' }

    # Load from bytes so the temp directory can be deleted cleanly in finally.
    $compiledAssembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($harnessDll))
    $monitorEngineType = $compiledAssembly.GetType('MonitorTools.Engine.MonitorEngine', $true)
    $workerConfigType = $compiledAssembly.GetType('MonitorTools.Engine.WorkerConfiguration', $true)
    $parityHarnessType = $compiledAssembly.GetType('ParityHarness', $true)
    $nonPublicStatic = [Reflection.BindingFlags]'Static,NonPublic'
    $csResolveInputCode = $monitorEngineType.GetMethod('ResolveInputCode', $nonPublicStatic)
    $csValidateConfig = $workerConfigType.GetMethod('Validate', $nonPublicStatic)
    $csJsonSerializer = ($workerConfigType.GetMethod('Json', $nonPublicStatic)).Invoke($null, @())

    . (Join-Path $root 'MonitorTools.Common.ps1')
    if (-not ('MockDdcCiForTests' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'MockDdcCi.cs') }

    # Extract $script:InputAliases, $script:PrimaryInputNames, and planning/input functions from Switch-MonitorInput.ps1.
    $tokens = $null; $parseErrors = $null
    $scriptAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'Switch-MonitorInput.ps1'), [ref]$tokens, [ref]$parseErrors)
    if (@($parseErrors).Count -ne 0) { throw 'Switch-MonitorInput.ps1 has parse errors.' }

    foreach ($varName in @('$script:InputAliases', '$script:PrimaryInputNames')) {
        $assignments = @($scriptAst.FindAll({ param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left.Extent.Text -eq $varName }, $true))
        if ($assignments.Count -ne 1) { throw "$varName was not found in Switch-MonitorInput.ps1." }
        . ([scriptblock]::Create($assignments[0].Extent.Text))
    }

    foreach ($fnName in @('Get-JsonPropertyValue', 'Get-PrimaryInputName', 'Resolve-InputCode', 'Get-PositionLabels',
        'Get-VcpValue', 'Find-MonitorBySavedSerial', 'Resolve-MonitorTarget', 'ConvertTo-Percent',
        'Get-SavedIdentitiesFromConfig', 'Get-AssignmentsFromProfile', 'New-MonitorPlan')) {
        $found = @($scriptAst.FindAll({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $fnName }, $true))
        if ($found.Count -ne 1) { throw "$fnName was not found in Switch-MonitorInput.ps1." }
        $fnText = $found[0].Extent.Text
        if ($fnName -eq 'Get-VcpValue') {
            if (-not $fnText.Contains('DdcCiNativeV3')) { throw 'Get-VcpValue native boundary marker changed.' }
            $fnText = $fnText.Replace('DdcCiNativeV3', 'MockDdcCiForTests')
        }
        . ([scriptblock]::Create($fnText))
    }

    $positiveInputs = @('0x05', '0X05', '0X1b', '0XFF', '0Xa', '0x7', '0', '17', '255', 'hdmi1', 'displayport1')
    $negativeInputs = @('+15', '0015', '256', '0x100', ' hdmi1 ', '')

    $pairs = foreach ($spelling in $positiveInputs) {
        $psCode = [int](Resolve-InputCode -InputName $spelling)
        $csCode = [int]$csResolveInputCode.Invoke($null, [object[]]@([string]$spelling))
        if ($csCode -ne $psCode) {
            throw "ResolveInputCode mismatch for '$spelling': PS=$psCode vs C#=$csCode."
        }

        $cfgJson = '{"schemaVersion":2,"profiles":{"other-pc":{"id-parity":' + $csJsonSerializer.Serialize($spelling) + '}}}'
        $psValid = Test-MonitorToolsConfig ($cfgJson | ConvertFrom-Json)
        if (-not $psValid) { throw "Test-MonitorToolsConfig rejected valid input '$spelling'." }
        $csConfigObj = [Collections.Generic.Dictionary[string, object]]$csJsonSerializer.DeserializeObject($cfgJson)
        [void]$csValidateConfig.Invoke($null, [object[]]@($csConfigObj))

        '{0}={1}' -f $spelling, $psCode
    }

    foreach ($badInput in $negativeInputs) {
        $psInputThrew = $false
        try { [void](Resolve-InputCode -InputName $badInput) }
        catch { $psInputThrew = $true }
        if (-not $psInputThrew) { throw "Switch-MonitorInput Resolve-InputCode unexpectedly accepted '$badInput'." }

        $csInputThrew = $false
        try { [void]$csResolveInputCode.Invoke($null, [object[]]@([string]$badInput)) }
        catch { $csInputThrew = $true }
        if (-not $csInputThrew) { throw "MonitorEngine.ResolveInputCode unexpectedly accepted '$badInput'." }

        $badJson = '{"schemaVersion":2,"profiles":{"other-pc":{"id-parity":' + $csJsonSerializer.Serialize($badInput) + '}}}'
        $psConfigThrew = $false
        try { [void](Test-MonitorToolsConfig ($badJson | ConvertFrom-Json)) }
        catch { $psConfigThrew = $true }
        if (-not $psConfigThrew) { throw "Test-MonitorToolsConfig unexpectedly accepted '$badInput'." }

        $csConfigThrew = $false
        $csBadObj = [Collections.Generic.Dictionary[string, object]]$csJsonSerializer.DeserializeObject($badJson)
        try { [void]$csValidateConfig.Invoke($null, [object[]]@($csBadObj)) }
        catch { $csConfigThrew = $true }
        if (-not $csConfigThrew) { throw "WorkerConfiguration.Validate unexpectedly accepted '$badInput'." }
    }

    # Cross-check H2 (live-ID filtered retry after serial change) and M10 (duplicate target rejection)
    # directly between MonitorEngine and Switch-MonitorInput.ps1 New-MonitorPlan.
    function New-ParityMonitors {
        param([hashtable[]]$Definitions)
        $specs = New-Object Collections.Generic.List[object]
        $inventory = New-Object Collections.Generic.List[object]
        foreach ($def in $Definitions) {
            $spec = New-Object ($compiledAssembly.GetType('ParityHarness+MonitorSpec', $true))
            $spec.Index = [int]$def.Index
            $spec.StableId = [string]$def.StableId
            $spec.IdentityStatus = [string]$def.IdentityStatus
            $spec.Serial = [string]$def.Serial
            $spec.Model = [string]$def.Model
            $spec.Left = [int]$def.Left
            $spec.Handle = [int64]$def.Index
            $spec.BrightnessMax = if ($def.ContainsKey('BrightnessMax')) { [uint32]$def.BrightnessMax } else { [uint32]0 }
            $spec.VolumeMax = if ($def.ContainsKey('VolumeMax')) { [uint32]$def.VolumeMax } else { [uint32]0 }
            $specs.Add($spec)

            $inventory.Add([pscustomobject]@{
                Index = [int]$def.Index
                Position = $null
                StableId = [string]$def.StableId
                IdentityStatus = [string]$def.IdentityStatus
                Serial = [string]$def.Serial
                Model = [string]$def.Model
                MonitorLeft = [int]$def.Left
                MonitorTop = 0
                Handle = [IntPtr][int]$def.Index
            })
        }
        $invArray = $inventory.ToArray()
        $labels = Get-PositionLabels $invArray
        foreach ($item in $invArray) { $item.Position = $labels[$item.Index] }
        foreach ($group in @($invArray | Group-Object StableId | Where-Object Count -gt 1)) {
            foreach ($item in $group.Group) { $item.IdentityStatus = 'ambiguous' }
        }
        return [pscustomobject]@{
            Specs = [Array]::CreateInstance($compiledAssembly.GetType('ParityHarness+MonitorSpec', $true), $specs.Count)
            SpecList = $specs
            Inventory = $invArray
        }
    }

    function Invoke-ParityComparison {
        param(
            [string]$CaseName,
            [hashtable[]]$MonitorDefs,
            [string]$ConfigJson,
            [string]$FilterMonitorId,
            [bool]$ExpectSuccess,
            [string]$ExpectedErrorPattern,
            [string[]]$ExpectedWrites,
            [int]$ExpectedVcpReads
        )
        $built = New-ParityMonitors -Definitions $MonitorDefs
        for ($i = 0; $i -lt $built.SpecList.Count; $i++) { $built.Specs.SetValue($built.SpecList[$i], $i) }

        $configFile = Join-Path $resolved ('parity-' + [Guid]::NewGuid().ToString('N') + '.json')
        [IO.File]::WriteAllText($configFile, $ConfigJson, (New-Object Text.UTF8Encoding($false)))

        $csOutcome = $parityHarnessType.GetMethod('RunProfile').Invoke($null, [object[]]@(
            $built.Specs.PSObject.BaseObject, ([string]$configFile).ToString(), 'other-pc', ([string]$FilterMonitorId).ToString()
        ))

        $Profile = 'other-pc'
        $psConfig = [IO.File]::ReadAllText($configFile) | ConvertFrom-Json
        $psSaved = Get-SavedIdentitiesFromConfig $psConfig
        $psAssignments = Get-AssignmentsFromProfile 'other-pc' $configFile $psConfig
        [MockDdcCiForTests]::Reset($built.Inventory.Count)
        [MockDdcCiForTests]::BrightnessMaximum = 100
        [MockDdcCiForTests]::VolumeMaximum = 100
        $psSuccess = $false
        $psError = $null
        $psPlan = $null
        $psWrites = @()
        try {
            $psPlan = New-MonitorPlan -Inventory $built.Inventory -Assignments $psAssignments -FilterMonitorId $FilterMonitorId -SavedIdentities $psSaved
            $psSuccess = $true
        }
        catch {
            $psError = $_.Exception.Message
        }
        if ($psSuccess -and $null -ne $psPlan) {
            $psWrites = @($psPlan | ForEach-Object { '{0}:{1}:{2}' -f $_.Monitor.Handle.ToInt64(), [int]$_.VcpCode, [uint32]$_.RawValue })
        }
        $psVcpReads = [MockDdcCiForTests]::VcpReads.Count

        if ($csOutcome.Success -ne $ExpectSuccess -or $psSuccess -ne $ExpectSuccess) {
            throw "Parity failure ($CaseName): expected Success=$ExpectSuccess, got C#=$($csOutcome.Success) ($($csOutcome.Error)), PS=$psSuccess ($psError)."
        }
        if ($csOutcome.VcpReads -ne $ExpectedVcpReads -or $psVcpReads -ne $ExpectedVcpReads) {
            throw "Parity failure ($CaseName): expected VcpReads=$ExpectedVcpReads, got C#=$($csOutcome.VcpReads), PS=$psVcpReads."
        }
        $csWritesJoined = @($csOutcome.Writes) -join ','
        $psWritesJoined = @($psWrites) -join ','
        $expectedJoined = @($ExpectedWrites) -join ','
        if ($csWritesJoined -cne $expectedJoined -or $psWritesJoined -cne $expectedJoined) {
            throw "Parity failure ($CaseName): expected writes '$expectedJoined', got C#='$csWritesJoined', PS='$psWritesJoined'."
        }
        if (-not $ExpectSuccess -and $ExpectedErrorPattern) {
            if ($csOutcome.Error -notlike $ExpectedErrorPattern) {
                throw "Parity failure ($CaseName): C# error '$($csOutcome.Error)' did not match '$ExpectedErrorPattern'."
            }
            if ($psError -notlike $ExpectedErrorPattern) {
                throw "Parity failure ($CaseName): PS error '$psError' did not match '$ExpectedErrorPattern'."
            }
        }
    }

    $twoMonitors = @(
        @{ Index = 1; StableId = 'id-one'; IdentityStatus = 'edid-serial'; Serial = 'SERIAL1'; Model = 'Test Panel 1'; Left = 0; BrightnessMax = 100; VolumeMax = 100 },
        @{ Index = 2; StableId = 'id-two'; IdentityStatus = 'edid-serial'; Serial = 'SERIAL2'; Model = 'Test Panel 2'; Left = 1920; BrightnessMax = 100; VolumeMax = 100 }
    )

    # H2 parity: live-ID / index / position filter resolves stale serial-changed entry while skipping unrelated missing target.
    $h2MixedConfig = '{"schemaVersion":2,"profiles":{"other-pc":{"id-stale":"hdmi1","id-other":"dp1"}},"monitors":{"id-stale":{"serial":"SERIAL2","model":"Test Panel 2","identityStatus":"edid-serial"},"id-other":{"serial":"SERIAL9","model":"Missing Panel","identityStatus":"edid-serial"}}}'
    foreach ($filter in @('id-two', '2', 'right')) {
        Invoke-ParityComparison -CaseName "H2-live-filter-$filter" -MonitorDefs $twoMonitors -ConfigJson $h2MixedConfig `
            -FilterMonitorId $filter -ExpectSuccess $true -ExpectedWrites @('2:96:17') -ExpectedVcpReads 0
    }

    # H2 parity: filtering by id-one skips a saved-serial assignment bound to id-two.
    $h2SplitConfig = '{"schemaVersion":2,"profiles":{"other-pc":{"id-one":"dp1","id-stale":"hdmi1"}},"monitors":{"id-stale":{"serial":"SERIAL2","model":"Test Panel 2","identityStatus":"edid-serial"}}}'
    Invoke-ParityComparison -CaseName 'H2-skip-other-serial' -MonitorDefs $twoMonitors -ConfigJson $h2SplitConfig `
        -FilterMonitorId 'id-one' -ExpectSuccess $true -ExpectedWrites @('1:96:15') -ExpectedVcpReads 0

    # H2 parity: live ID already bound in monitors refuses saved-serial fallback for stale ID.
    $h2AlreadyBoundConfig = '{"schemaVersion":2,"profiles":{"other-pc":{"id-stale":"hdmi1"}},"monitors":{"id-stale":{"serial":"SERIAL2","model":"Test Panel 2","identityStatus":"edid-serial"},"id-two":{"serial":"SERIAL2","model":"Test Panel 2","identityStatus":"edid-serial"}}}'
    Invoke-ParityComparison -CaseName 'H2-already-bound-live-id' -MonitorDefs $twoMonitors -ConfigJson $h2AlreadyBoundConfig `
        -FilterMonitorId 'id-two' -ExpectSuccess $false -ExpectedErrorPattern '*not included in profile*' -ExpectedWrites @() -ExpectedVcpReads 0

    # H2 parity: two live monitors with distinct StableIds sharing the saved serial/model fail closed on filter.
    $dupSerialMonitors = @(
        @{ Index = 1; StableId = 'id-two-a'; IdentityStatus = 'edid-serial'; Serial = 'SERIAL-DUP'; Model = 'Dup Panel'; Left = 0 },
        @{ Index = 2; StableId = 'id-two-b'; IdentityStatus = 'edid-serial'; Serial = 'SERIAL-DUP'; Model = 'Dup Panel'; Left = 1920 }
    )
    $h2AmbConfig = '{"schemaVersion":2,"profiles":{"other-pc":{"id-stale":"hdmi1"}},"monitors":{"id-stale":{"serial":"SERIAL-DUP","model":"Dup Panel","identityStatus":"edid-serial"}}}'
    Invoke-ParityComparison -CaseName 'H2-filtered-serial-ambiguity' -MonitorDefs $dupSerialMonitors -ConfigJson $h2AmbConfig `
        -FilterMonitorId 'id-two-a' -ExpectSuccess $false -ExpectedErrorPattern '*is ambiguous*no writes were attempted*' -ExpectedWrites @() -ExpectedVcpReads 0

    # M10 parity: duplicate resolved target rejection with zero writes and zero VCP reads.
    $m10Cases = @(
        @{ Name = 'M10-dup-index-position'; Profile = '{"1":"hdmi1","left":"dp1"}'; Pattern = '*assigned more than once for input; no writes were attempted*' },
        @{ Name = 'M10-dup-all-position'; Profile = '{"all":"hdmi1","left":"dp1"}'; Pattern = '*assigned more than once for input; no writes were attempted*' },
        @{ Name = 'M10-dup-id-scene-input'; Profile = '{"id-one":"hdmi1","1":{"input":"dp1"}}'; Pattern = '*assigned more than once for input; no writes were attempted*' },
        @{ Name = 'M10-dup-brightness'; Profile = '{"1":{"brightness":30},"left":{"brightness":60}}'; Pattern = '*assigned more than once for brightness; no writes were attempted*' },
        @{ Name = 'M10-dup-volume'; Profile = '{"1":{"volume":10},"left":{"volume":20}}'; Pattern = '*assigned more than once for volume; no writes were attempted*' },
        @{ Name = 'M10-late-dup-after-scene'; Profile = '{"id-one":{"brightness":50},"2":"hdmi1","right":"dp1"}'; Pattern = '*assigned more than once for input; no writes were attempted*' }
    )
    foreach ($case in $m10Cases) {
        $cfg = '{"schemaVersion":2,"profiles":{"other-pc":' + $case.Profile + '}}'
        Invoke-ParityComparison -CaseName $case.Name -MonitorDefs $twoMonitors -ConfigJson $cfg `
            -FilterMonitorId $null -ExpectSuccess $false -ExpectedErrorPattern $case.Pattern -ExpectedWrites @() -ExpectedVcpReads 0
    }

    # M10 positive control: distinct VCP codes across separate assignments for the same monitor succeed.
    $m10DistinctCfg = '{"schemaVersion":2,"profiles":{"other-pc":{"left":"hdmi1","1":{"brightness":40}}}}'
    Invoke-ParityComparison -CaseName 'M10-distinct-features' -MonitorDefs $twoMonitors -ConfigJson $m10DistinctCfg `
        -FilterMonitorId $null -ExpectSuccess $true -ExpectedWrites @('1:96:17', '1:16:40') -ExpectedVcpReads 1

    & $executable --script-input-codes ($pairs -join '|')
    if ($LASTEXITCODE -ne 0) { throw "Compiled engine tests failed with exit code $LASTEXITCODE." }
    Write-Output 'PASS: cross-engine input, config validation, H2 filtered serial, and M10 duplicate target parity.'
}
finally {
    if ([IO.Directory]::Exists($resolved)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
