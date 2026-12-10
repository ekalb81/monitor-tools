# Headless tests of the setup window's configuration builder and stale-profile detection.
# Each scenario runs in a bounded STA child so an unexpected modal dialog cannot hang CI.
# Nothing here installs, switches inputs, or reads the real installation.
[CmdletBinding()]
param(
    [string]$Scenario,
    [string]$SetupAssembly,
    [string]$WorkRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Web.Extensions
Add-Type -AssemblyName System.Windows.Forms

function Assert-True {
    param($Value, [string]$Message)
    if (-not $Value) { throw $Message }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -cne $Expected) { throw "$Message -- expected '$Expected', received '$Actual'." }
}

function Get-Flags { return [Reflection.BindingFlags]'Instance,Static,Public,NonPublic' }

function ConvertFrom-TestJson {
    param([string]$Json)
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    return [Collections.Generic.Dictionary[string, object]]$serializer.DeserializeObject($Json)
}

function Get-Map {
    param([Collections.Generic.Dictionary[string, object]]$Parent, [string]$Name)
    return [Collections.Generic.Dictionary[string, object]]$Parent[$Name]
}

function Get-SetupType { return [Reflection.Assembly]::LoadFrom($SetupAssembly).GetType('SetupWindow', $true) }

function New-SetupWindow {
    param([string]$Target)
    $type = Get-SetupType
    $staging = Join-Path $WorkRoot 'staging'
    [void][IO.Directory]::CreateDirectory($staging)
    if ([string]::IsNullOrWhiteSpace($Target)) {
        $constructor = $type.GetConstructors((Get-Flags)) | Where-Object { $_.GetParameters().Count -eq 2 } | Select-Object -First 1
        return $constructor.Invoke([Reflection.BindingFlags]::Default, $null, [object[]]@([string]$staging, [bool]$true), $null)
    }
    $constructor = $type.GetConstructors((Get-Flags)) | Where-Object { $_.GetParameters().Count -eq 3 } | Select-Object -First 1
    return $constructor.Invoke([Reflection.BindingFlags]::Default, $null, [object[]]@([string]$staging, [bool]$true, [string]$Target), $null)
}

# The unary comma keeps collections (rows, rebound IDs) from being unrolled by the pipeline.
function Get-Field { param($Target, [string]$Name) return ,($Target.GetType().GetField($Name, (Get-Flags)).GetValue($Target)) }
function Set-Field { param($Target, [string]$Name, $Value) $Target.GetType().GetField($Name, (Get-Flags)).SetValue($Target, $Value) }
function Invoke-Member {
    param($Target, [string]$Name, [object[]]$Arguments = @())
    return $Target.GetType().GetMethod($Name, (Get-Flags)).Invoke($Target, $Arguments)
}

function Add-Monitor {
    param($Window, [string]$Position, [string]$Id, $Saved)
    $monitor = ConvertFrom-TestJson ('{"Position":"' + $Position + '","StableId":"' + $Id + '","IdentityStatus":"edid-serial","Model":"Samsung","Serial":"S-' + $Id + '","DevicePath":"path-' + $Id + '","MonitorLeft":0,"MonitorTop":0,"MonitorRight":1920,"MonitorBottom":1080}')
    [void](Invoke-Member $Window 'AddRow' @($monitor, $Saved))
    $rows = [Collections.IList](Get-Field $Window 'rows')
    return $rows[$rows.Count - 1]
}

function Invoke-Build {
    param($Window, [bool]$KeepUndetected = $true)
    return [Collections.Generic.Dictionary[string, object]](Invoke-Member $Window 'BuildConfigurationCore' @($KeepUndetected))
}

function Get-SortedKeys {
    param([Collections.Generic.Dictionary[string, object]]$Map)
    return (@($Map.Keys | Sort-Object) -join ',')
}

function Invoke-Undetected {
    $window = New-SetupWindow
    try {
        $existing = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-aaaaaaaaaaaaaaaaaaaa":{"label":"A"},"id-bbbbbbbbbbbbbbbbbbbb":{"label":"B"},"id-cccccccccccccccccccc":{"label":"Asleep","calibration":{"status":"verified"}}},"profiles":{"this-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"displayport1","id-bbbbbbbbbbbbbbbbbbbb":"displayport1","id-cccccccccccccccccccc":{"input":"0x05","brightness":30,"volume":10}},"other-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"hdmi1","id-bbbbbbbbbbbbbbbbbbbb":"hdmi1","id-cccccccccccccccccccc":{"input":"0x0f","brightness":60}},"split":{"id-cccccccccccccccccccc":"hdmi1"}},"hotkeys":{}}'
        Set-Field $window 'existing' $existing
        [void](Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $existing)
        [void](Add-Monitor $window 'right' 'id-bbbbbbbbbbbbbbbbbbbb' $existing)
        $result = Invoke-Build $window
        $profiles = Get-Map $result 'profiles'
        $thisPc = Get-Map $profiles 'this-pc'; $otherPc = Get-Map $profiles 'other-pc'
        Assert-Equal (Get-SortedKeys $thisPc) 'id-aaaaaaaaaaaaaaaaaaaa,id-bbbbbbbbbbbbbbbbbbbb,id-cccccccccccccccccccc' 'An undetected monitor keeps its this-pc assignment'
        Assert-Equal (Get-SortedKeys $otherPc) 'id-aaaaaaaaaaaaaaaaaaaa,id-bbbbbbbbbbbbbbbbbbbb,id-cccccccccccccccccccc' 'An undetected monitor keeps its other-pc assignment'
        $asleepThis = [Collections.Generic.Dictionary[string, object]]$thisPc['id-cccccccccccccccccccc']
        Assert-Equal ([string]$asleepThis['input']) '0x05' 'Undetected input is unchanged'
        Assert-Equal ([int]$asleepThis['brightness']) 30 'Undetected brightness is unchanged'
        Assert-Equal ([int]$asleepThis['volume']) 10 'Undetected volume is unchanged'
        Assert-Equal ([int]([Collections.Generic.Dictionary[string, object]]$otherPc['id-cccccccccccccccccccc'])['brightness']) 60 'Undetected other-pc scene is unchanged'
        Assert-Equal ([string]$thisPc['id-aaaaaaaaaaaaaaaaaaaa']) 'displayport1' 'Detected monitor input is rebuilt from the window'
        Assert-True ((Get-Map $result 'monitors').ContainsKey('id-cccccccccccccccccccc')) 'The undetected monitor record is kept'
        Assert-True ($profiles.ContainsKey('split')) 'Custom profiles are kept'
        Assert-Equal ([int](Get-Field $window 'preservedUndetectedCount')) 1 'One undetected monitor is counted'
        $type = Get-SetupType
        $message = $type.GetMethod('PreservedUndetectedMessage', (Get-Flags))
        Assert-Equal ([string]$message.Invoke($null, @(1))) ' 1 saved monitor that was not detected kept its saved settings.' 'Singular install message'
        Assert-Equal ([string]$message.Invoke($null, @(3))) ' 3 saved monitors that were not detected kept their saved settings.' 'Plural install message'
        Assert-Equal ([string]$message.Invoke($null, @(0))) '' 'No message when every saved monitor was detected'

        $testOnly = Invoke-Build $window $false
        Assert-Equal (Get-SortedKeys (Get-Map (Get-Map $testOnly 'profiles') 'this-pc')) 'id-aaaaaaaaaaaaaaaaaaaa,id-bbbbbbbbbbbbbbbbbbbb' 'A physical full-profile test covers only detected monitors'
        Assert-Equal ([int](Get-Field $window 'preservedUndetectedCount')) 0 'The test configuration preserves nothing'
    }
    finally { $window.Dispose() }
}

function Invoke-Rebind {
    $window = New-SetupWindow
    try {
        $existing = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-aaaaaaaaaaaaaaaaaaaa":{"label":"A"},"id-dddddddddddddddddddd":{"label":"Old"}},"profiles":{"this-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"displayport1","id-dddddddddddddddddddd":{"input":"displayport1","brightness":40}},"other-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"hdmi1","id-dddddddddddddddddddd":"hdmi1"}}}'
        Set-Field $window 'existing' $existing
        [void](Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $existing)
        $newRow = Add-Monitor $window 'right' 'id-eeeeeeeeeeeeeeeeeeee' $existing
        # The Identify flow calls this after the user confirms the replacement.
        [void](Invoke-Member $window 'RemapSavedMonitor' @('id-dddddddddddddddddddd', 'id-eeeeeeeeeeeeeeeeeeee'))
        Assert-Equal ([string]$newRow.GetType().GetField('LabelBox', (Get-Flags)).GetValue($newRow).Text) 'Old' 'RemapSavedMonitor copies the saved monitor label into LabelBox'
        Assert-Equal ([string]$newRow.GetType().GetField('ThisInput', (Get-Flags)).GetValue($newRow).Text) 'DisplayPort 1' 'RemapSavedMonitor populates ThisInput'
        Assert-Equal ([string]$newRow.GetType().GetField('OtherInput', (Get-Flags)).GetValue($newRow).Text) 'HDMI 1' 'RemapSavedMonitor populates OtherInput'
        $newRow.GetType().GetField('ThisInput', (Get-Flags)).GetValue($newRow).Text = 'DisplayPort 1'
        $newRow.GetType().GetField('OtherInput', (Get-Flags)).GetValue($newRow).Text = 'HDMI 1'
        $result = Invoke-Build $window
        $profiles = Get-Map $result 'profiles'
        Assert-Equal (Get-SortedKeys (Get-Map $profiles 'this-pc')) 'id-aaaaaaaaaaaaaaaaaaaa,id-eeeeeeeeeeeeeeeeeeee' 'A rebound ID is not carried forward'
        Assert-Equal (Get-SortedKeys (Get-Map $profiles 'other-pc')) 'id-aaaaaaaaaaaaaaaaaaaa,id-eeeeeeeeeeeeeeeeeeee' 'A rebound ID is not carried forward in other-pc'
        Assert-True (-not (Get-Map $result 'monitors').ContainsKey('id-dddddddddddddddddddd')) 'A rebound monitor record is not resurrected'
        Assert-Equal ([int]([Collections.Generic.Dictionary[string, object]](Get-Map $profiles 'this-pc')['id-eeeeeeeeeeeeeeeeeeee'])['brightness']) 40 'The rebound scene moves to the new identity'
        Assert-Equal ([int](Get-Field $window 'preservedUndetectedCount')) 0 'A rebound monitor is not counted as undetected'
        # Even if stale data still names the old ID, an explicit rebind keeps it out.
        (Get-Map (Get-Map $existing 'profiles') 'this-pc')['id-dddddddddddddddddddd'] = 'hdmi2'
        $result = Invoke-Build $window
        Assert-True (-not (Get-Map (Get-Map $result 'profiles') 'this-pc').ContainsKey('id-dddddddddddddddddddd')) 'An explicitly rebound ID never comes back'
    }
    finally { $window.Dispose() }
}

function Invoke-LegacyPositions {
    $window = New-SetupWindow
    try {
        # Only stable-ID keys are carried forward. Position, index, and malformed ID keys are rebuilt
        # from the displays present, so the missing 'center', '3', and 'id-short' are not kept.
        $existing = ConvertFrom-TestJson '{"profiles":{"this-pc":{"left":"hdmi1","center":"displayport1","right":"hdmi1","3":"hdmi2","position-4":"hdmi2","id-short":"hdmi1","id-cccccccccccccccccccc":"hdmi2"},"other-pc":{"left":"displayport1","center":"hdmi1","right":"displayport1"}}}'
        Set-Field $window 'existing' $existing
        [void](Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $existing)
        [void](Add-Monitor $window 'right' 'id-bbbbbbbbbbbbbbbbbbbb' $existing)
        $result = Invoke-Build $window
        $thisPc = Get-Map (Get-Map $result 'profiles') 'this-pc'
        Assert-Equal (Get-SortedKeys $thisPc) 'id-aaaaaaaaaaaaaaaaaaaa,id-bbbbbbbbbbbbbbbbbbbb,id-cccccccccccccccccccc' 'Only an undetected stable ID is carried; position and index keys are not'
        Assert-Equal (Get-SortedKeys (Get-Map (Get-Map $result 'profiles') 'other-pc')) 'id-aaaaaaaaaaaaaaaaaaaa,id-bbbbbbbbbbbbbbbbbbbb' 'A missing legacy position is not carried'
        Assert-Equal ([string]$thisPc['id-aaaaaaaaaaaaaaaaaaaa']) 'hdmi1' 'Legacy position prefill becomes the stable ID assignment'
        Assert-Equal ([int](Get-Field $window 'preservedUndetectedCount')) 1 'Only the stable ID is counted'
    }
    finally { $window.Dispose() }
}
function Invoke-Hotkeys {
    $window = New-SetupWindow
    try {
        $hotkeyBox = [Windows.Forms.CheckBox](Get-Field $window 'hotkeys')
        $cases = @(
            @{ Json = '"hotkeys":{"split":"Ctrl+Alt+9"}'; Checked = $true; Expected = 'split=Ctrl+Alt+9'; ExpectedInitialChecked = $true; Message = 'An existing hotkey set is never added to' },
            @{ Json = '"hotkeys":{"this-pc":"Ctrl+Shift+1"}'; Checked = $true; Expected = 'this-pc=Ctrl+Shift+1'; ExpectedInitialChecked = $true; Message = 'A partial default set is not completed' },
            @{ Json = '"hotkeys":{}'; Checked = $true; Expected = 'other-pc=Ctrl+Alt+2,this-pc=Ctrl+Alt+1'; ExpectedInitialChecked = $false; Message = 'Defaults are added when the section is empty' },
            @{ Json = '"settings":{}'; Checked = $true; Expected = 'other-pc=Ctrl+Alt+2,this-pc=Ctrl+Alt+1'; ExpectedInitialChecked = $false; Message = 'Defaults are added when the section is absent' },
            @{ Json = '"hotkeys":{"split":"Ctrl+Alt+9"}'; Checked = $false; Expected = ''; ExpectedInitialChecked = $true; Message = 'Unchecking hotkeys clears them' },
            @{ Json = '"settings":{"hotkeys":{"this-pc":"Ctrl+Shift+1"}}'; Checked = $true; Expected = 'this-pc=Ctrl+Shift+1'; ExpectedInitialChecked = $true; Message = 'Legacy settings.hotkeys is read when top-level hotkeys is absent' },
            @{ Json = '"settings":{"hotkeys":{"this-pc":"Ctrl+Shift+1"}}'; Checked = $false; Expected = ''; ExpectedInitialChecked = $true; Message = 'Unchecking hotkeys clears legacy settings.hotkeys too' },
            @{ Json = '"hotkeys":{},"settings":{"hotkeys":{"this-pc":"Ctrl+Alt+9"}}'; Checked = $false; Expected = ''; ExpectedInitialChecked = $false; Message = 'Empty top-level hotkeys shadows legacy settings.hotkeys' },
            @{ Json = '"hotkeys":null,"settings":{"hotkeys":{"this-pc":"Ctrl+Alt+9"}}'; Checked = $false; Expected = ''; ExpectedInitialChecked = $false; Message = 'Null top-level hotkeys shadows legacy settings.hotkeys' }
        )
        foreach ($case in $cases) {
            $existing = ConvertFrom-TestJson ('{"schemaVersion":2,"profiles":{"this-pc":{"id-a":"displayport1"},"other-pc":{"id-a":"hdmi1"}},' + $case.Json + '}')
            Set-Field $window 'existing' $existing
            $hotkeyBox.Checked = $false
            [void](Invoke-Member $window 'LoadComputerNames')
            Assert-Equal ([bool]$hotkeyBox.Checked) ([bool]$case.ExpectedInitialChecked) ("LoadComputerNames hotkey checkbox state: $($case.Message)")
            [void](Invoke-Member $window 'ResetTable')
            [void](Add-Monitor $window 'center' 'id-a' $existing)
            $hotkeyBox.Checked = $case.Checked
            $built = Invoke-Build $window
            $hotkeys = Get-Map $built 'hotkeys'
            $actual = (@($hotkeys.Keys | Sort-Object | ForEach-Object { "$_=$($hotkeys[$_])" }) -join ',')
            Assert-Equal $actual $case.Expected $case.Message
            $settings = Get-Map $built 'settings'
            Assert-True (-not $settings.ContainsKey('hotkeys')) ("settings.hotkeys must be removed when saving: $($case.Message)")
        }
        $existingHotkeysMethod = (Get-SetupType).GetMethod('ExistingHotkeys', (Get-Flags))
        Assert-True ($null -eq $existingHotkeysMethod.Invoke($null, [object[]]@($null))) 'ExistingHotkeys handles null config'
    }
    finally { $window.Dispose() }
}

function Get-BytesSha256 {
    param([byte[]]$Bytes)
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}

function Invoke-Snapshot {
    $type = Get-SetupType
    $read = $type.GetMethod('ReadConfigurationSnapshot', (Get-Flags))
    $path = Join-Path $WorkRoot 'snapshot.json'
    $bytes = [byte[]](@(0xEF, 0xBB, 0xBF) + [Text.Encoding]::UTF8.GetBytes('{"profiles":{"a":{"x":"hdmi1"}}}'))
    [IO.File]::WriteAllBytes($path, $bytes)
    $arguments = [object[]]@([string]$path, $null)
    $hash = [string]$read.Invoke($null, $arguments)
    Assert-Equal $hash (Get-BytesSha256 $bytes) 'The hash covers the exact bytes read, including the byte order mark'
    Assert-Equal ([string]$arguments[1]) '{"profiles":{"a":{"x":"hdmi1"}}}' 'The text is decoded from the same bytes'
    $arguments = [object[]]@([string](Join-Path $WorkRoot 'missing.json'), $null)
    Assert-Equal ([string]$read.Invoke($null, $arguments)) 'absent' 'A missing file is recorded as absent'
    Assert-True ($null -eq $arguments[1]) 'A missing file has no text'
    $arguments = [object[]]@([string](Join-Path $WorkRoot 'no-such-directory\profiles.json'), $null)
    Assert-Equal ([string]$read.Invoke($null, $arguments)) 'absent' 'A missing directory is recorded as absent'

    $window = New-SetupWindow
    try {
        ([Windows.Forms.CheckBox](Get-Field $window 'hotkeys')).Checked = $true
        ([Windows.Forms.CheckBox](Get-Field $window 'startAtLogin')).Checked = $false
        Set-Field $window 'existingConfigHash' $hash
        $arguments = [string](Invoke-Member $window 'BuildInstallArguments' @('C:\staging\chosen-profiles.json'))
        Assert-True ($arguments.StartsWith('-Unattended -ConfigurationFile "C:\staging\chosen-profiles.json" -InstallDirectory "')) "Install arguments keep their form: $arguments"
        Assert-True ($arguments.Contains(' -EnableHotkeys') -and -not $arguments.Contains('-StartAtLogin')) "Install arguments carry the window choices: $arguments"
        Assert-True ($arguments.EndsWith(' -ExpectedConfigurationHash "' + $hash + '"')) "Install arguments carry the profile hash: $arguments"
        Set-Field $window 'existingConfigHash' 'absent'
        Assert-True (([string](Invoke-Member $window 'BuildInstallArguments' @('C:\x.json'))).EndsWith(' -ExpectedConfigurationHash "absent"')) 'An absent profile file is passed on'
        Set-Field $window 'existingConfigHash' $null
        Assert-True (-not ([string](Invoke-Member $window 'BuildInstallArguments' @('C:\x.json'))).Contains('ExpectedConfigurationHash')) 'Without a snapshot no expectation is passed'
    }
    finally { $window.Dispose() }
}

function Invoke-Detect {
    param($Window)
    $task = [Threading.Tasks.Task](Invoke-Member $Window 'Detect')
    $deadline = [DateTime]::UtcNow.AddSeconds(25)
    while (-not $task.IsCompleted -and [DateTime]::UtcNow -lt $deadline) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 25 }
    if (-not $task.IsCompleted) { throw 'Detection did not finish.' }
    if ($task.IsFaulted) { throw $task.Exception }
}

function Invoke-DetectSnapshot {
    # A fake installation target and detection script: no hardware and no real installation are read.
    $staging = Join-Path $WorkRoot 'staging'
    [void][IO.Directory]::CreateDirectory($staging)
    [IO.File]::WriteAllText((Join-Path $staging 'Detect-Monitors.ps1'), "Write-Output '[]'")
    $target = Join-Path $WorkRoot 'Installed'
    [void][IO.Directory]::CreateDirectory($target)
    [IO.File]::WriteAllText((Join-Path $target 'install-manifest.json'), '{"product":"Monitor Tools"}')
    $config = Join-Path $WorkRoot 'profiles.json'
    [IO.File]::WriteAllText((Join-Path $target 'config-path.txt'), $config)
    [IO.File]::WriteAllText($config, '{"schemaVersion":2,"profiles":{"this-pc":{"id-a":"displayport1"}}}')
    $window = New-SetupWindow -Target $target
    try {
        Set-Field $window 'existing' (ConvertFrom-TestJson '{"schemaVersion":2,"profiles":{}}')
        [void](Invoke-Member $window 'RemapSavedMonitor' @('id-stale', 'id-other'))
        Invoke-Detect $window
        Assert-Equal ([string](Get-Field $window 'existingConfigHash')) (Get-BytesSha256 ([IO.File]::ReadAllBytes($config))) 'Detection records the hash of the profiles it read'
        Assert-True ($null -ne (Get-Field $window 'existing')) 'Detection loads the saved profiles'
        Assert-Equal ([int](Get-Field $window 'reboundIds').Count) 0 'Refreshing discards rebinds made against the previous snapshot'
        [IO.File]::WriteAllText($config, '{"schemaVersion":2,"profiles":{"this-pc":{"id-a":"hdmi1"}}}')
        Invoke-Detect $window
        Assert-Equal ([string](Get-Field $window 'existingConfigHash')) (Get-BytesSha256 ([IO.File]::ReadAllBytes($config))) 'Refreshing records the new profile hash'
        [IO.File]::Delete($config)
        Invoke-Detect $window
        Assert-Equal ([string](Get-Field $window 'existingConfigHash')) 'absent' 'A missing profile file is recorded as absent'
    }
    finally { Set-Field $window 'busy' $false; $window.Dispose() }
}

function Invoke-Unreadable {
    $staging = Join-Path $WorkRoot 'staging'
    [void][IO.Directory]::CreateDirectory($staging)
    [IO.File]::WriteAllText((Join-Path $staging 'Detect-Monitors.ps1'), "Write-Output '[{""Position"":""center"",""StableId"":""id-aaaaaaaaaaaaaaaaaaaa"",""IdentityStatus"":""edid-serial"",""Model"":""Display""}]'")
    $target = Join-Path $WorkRoot 'Installed'
    [void][IO.Directory]::CreateDirectory($target)
    [IO.File]::WriteAllText((Join-Path $target 'install-manifest.json'), '{"product":"Monitor Tools"}')
    $config = Join-Path $WorkRoot 'profiles.json'
    [IO.File]::WriteAllText((Join-Path $target 'config-path.txt'), $config)
    [IO.File]::WriteAllText($config, '{"schemaVersion":2,"profiles":{"this-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"displayport1"},"other-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"hdmi1"}}}')
    $read = (Get-SetupType).GetMethod('ReadConfigurationSnapshot', (Get-Flags))
    $window = New-SetupWindow -Target $target
    try {
        $install = [Windows.Forms.Button](Get-Field $window 'install')
        $status = [Windows.Forms.Label](Get-Field $window 'status')
        Invoke-Detect $window
        Assert-True ($install.Enabled) 'A readable profile file allows installation'
        Assert-True ($null -ne (Get-Field $window 'existingConfigHash')) 'A readable profile file is hashed'

        # A file that exists but cannot be read (held open by another process) blocks setup.
        $lock = [IO.File]::Open($config, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $thrown = $null
            try { [void]$read.Invoke($null, [object[]]@([string]$config, $null)) } catch { $thrown = $_.Exception.InnerException }
            Assert-True ($null -ne $thrown -and $thrown.GetType().Name -eq 'ConfigurationReadException') "An unreadable file is an error, not an absent file: $thrown"
            Invoke-Detect $window
            Assert-True ($null -eq (Get-Field $window 'existingConfigHash')) 'No hash is recorded for an unreadable file'
            Assert-True ($null -eq (Get-Field $window 'existing')) 'Setup does not start from scratch over an unreadable file'
            Assert-Equal ([Collections.IList](Get-Field $window 'rows')).Count 0 'No monitors are offered after an unreadable file'
            Assert-True (-not $install.Enabled) 'Install is blocked until detection is rerun'
            Assert-True ($status.Text.StartsWith('Saved profiles could not be read')) "The status explains the block: $($status.Text)"
        }
        finally { $lock.Dispose() }
        Invoke-Detect $window
        Assert-True ($install.Enabled) 'Refreshing after the file is released allows installation again'

        # A file that reads but does not parse still has its hash passed, so the stale-window guard applies.
        [IO.File]::WriteAllText($config, '{ not json')
        Invoke-Detect $window
        Assert-Equal ([string](Get-Field $window 'existingConfigHash')) (Get-BytesSha256 ([IO.File]::ReadAllBytes($config))) 'An unparseable file is still hashed'
        Assert-True ($null -eq (Get-Field $window 'existing')) 'An unparseable file is not used as profiles'
        Assert-True (([string](Invoke-Member $window 'BuildInstallArguments' @('C:\x.json'))).Contains('-ExpectedConfigurationHash')) 'The hash of an unparseable file reaches the installer'
    }
    finally { Set-Field $window 'busy' $false; $window.Dispose() }
}

function Invoke-ConfigPrecedence {
    # Setup.cs and Install.ps1 (through MonitorTools.Common.ps1) must choose the same profile file.
    . (Join-Path (Split-Path -Parent $PSScriptRoot) 'MonitorTools.Common.ps1')
    $resolve = (Get-SetupType).GetMethod('ResolveExistingConfig', [Reflection.BindingFlags]'Static,NonPublic')
    $states = @(
        @{ Name = 'nothing'; Pointer = $null; Data = $false; Legacy = $false; Custom = $false },
        @{ Name = 'data only'; Pointer = $null; Data = $true; Legacy = $false; Custom = $false },
        @{ Name = 'legacy only'; Pointer = $null; Data = $false; Legacy = $true; Custom = $false },
        @{ Name = 'data and legacy'; Pointer = $null; Data = $true; Legacy = $true; Custom = $false },
        @{ Name = 'pointer to existing file'; Pointer = 'custom'; Data = $true; Legacy = $true; Custom = $true },
        @{ Name = 'pointer to missing file, legacy'; Pointer = 'custom'; Data = $false; Legacy = $true; Custom = $false },
        @{ Name = 'pointer to missing file, data'; Pointer = 'custom'; Data = $true; Legacy = $false; Custom = $false },
        @{ Name = 'relative pointer'; Pointer = 'relative'; Data = $false; Legacy = $true; Custom = $false },
        @{ Name = 'relative pointer, data'; Pointer = 'relative'; Data = $true; Legacy = $true; Custom = $false },
        @{ Name = 'empty pointer'; Pointer = 'empty'; Data = $false; Legacy = $true; Custom = $false }
    )
    $index = 0
    foreach ($defaultBranch in @($false, $true)) {
        foreach ($state in $states) {
            $index++
            $root = Join-Path $WorkRoot ("case-$index")
            $install = Join-Path $root 'app'
            [void][IO.Directory]::CreateDirectory($install)
            $defaultInstall = if ($defaultBranch) { $install } else { Join-Path $root 'elsewhere\app' }
            $dataDirectory = if ($defaultBranch) { Join-Path $root 'data' } else { "$install.data" }
            $custom = Join-Path $root 'custom\profiles.json'
            if ($state.Data) { [void][IO.Directory]::CreateDirectory($dataDirectory); [IO.File]::WriteAllText((Join-Path $dataDirectory 'monitor-profiles.json'), '{}') }
            if ($state.Legacy) { [IO.File]::WriteAllText((Join-Path $install 'monitor-profiles.json'), '{}') }
            if ($state.Custom) { [void][IO.Directory]::CreateDirectory((Split-Path -Parent $custom)); [IO.File]::WriteAllText($custom, '{}') }
            switch ($state.Pointer) {
                'custom' { [IO.File]::WriteAllText((Join-Path $install 'config-path.txt'), $custom) }
                'relative' {
                    [IO.File]::WriteAllText((Join-Path $install 'config-path.txt'), 'relative.json')
                    [IO.File]::WriteAllText((Join-Path $install 'relative.json'), '{}')
                }
                'empty' { [IO.File]::WriteAllText((Join-Path $install 'config-path.txt'), '  ') }
            }
            $fromSetup = [string]$resolve.Invoke($null, [object[]]@([string]$install, [string]$defaultInstall))
            $fromInstaller = (Resolve-MonitorToolsConfigLocation -InstallDirectory $install -DefaultInstallDirectory $defaultInstall).ObservedConfigPath
            if (-not $fromSetup.Equals($fromInstaller, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Setup and installer disagree for '$($state.Name)' (default branch: $defaultBranch): '$fromSetup' versus '$fromInstaller'."
            }
            $expected = if ($state.Pointer -eq 'custom' -and $state.Custom) { $custom }
            elseif ($state.Data) { Join-Path $dataDirectory 'monitor-profiles.json' }
            elseif ($state.Legacy) { Join-Path $install 'monitor-profiles.json' }
            else { Join-Path $dataDirectory 'monitor-profiles.json' }
            Assert-Equal $fromSetup.ToLowerInvariant() ([IO.Path]::GetFullPath($expected)).ToLowerInvariant() "Expected precedence for '$($state.Name)' (default branch: $defaultBranch)"
        }
    }
}

function Invoke-SerialRebind {
    $setupType = Get-SetupType
    $assembly = $setupType.Assembly
    $rowType = $assembly.GetType('MonitorRow', $true)
    $findMethod = $setupType.GetMethod('FindUniqueSerialRebind', (Get-Flags))

    $newRowObj = [Activator]::CreateInstance($rowType, $true)
    $rowType.GetField('StableId', (Get-Flags)).SetValue($newRowObj, 'id-eeeeeeeeeeeeeeeeeeee')
    $rowType.GetField('IdentityStatus', (Get-Flags)).SetValue($newRowObj, 'edid-serial')
    $rowType.GetField('Serial', (Get-Flags)).SetValue($newRowObj, ' SN100 ')
    $rowType.GetField('Model', (Get-Flags)).SetValue($newRowObj, 'Samsung G60SD')

    $detected = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [void]$detected.Add('id-eeeeeeeeeeeeeeeeeeee')

    # Unique match with trimmed serial and matching model.
    $uniqueConfig = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"identityStatus":"edid-serial","serial":"SN100","model":"Samsung G60SD"},"id-ffffffffffffffffffff":{"identityStatus":"edid-serial","serial":"SN200","model":"Samsung G60SD"}}}'
    Assert-Equal ([string]$findMethod.Invoke($null, [object[]]@($uniqueConfig, $newRowObj, $detected.PSObject.BaseObject))) 'id-dddddddddddddddddddd' 'Unique saved serial match is returned'

    # Saved entry with no model recorded matches on serial alone.
    $noModelConfig = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"identityStatus":"edid-serial","serial":"SN100"}}}'
    Assert-Equal ([string]$findMethod.Invoke($null, [object[]]@($noModelConfig, $newRowObj, $detected.PSObject.BaseObject))) 'id-dddddddddddddddddddd' 'Saved monitor without model matches on serial'

    # Model mismatch does not match.
    $modelMismatch = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"identityStatus":"edid-serial","serial":"SN100","model":"Different Model"}}}'
    Assert-True ($null -eq $findMethod.Invoke($null, [object[]]@($modelMismatch, $newRowObj, $detected.PSObject.BaseObject))) 'Model mismatch prevents serial rebind'

    # Ambiguous saved entries (two undetected monitors sharing serial & model) return null.
    $ambiguousConfig = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"identityStatus":"edid-serial","serial":"SN100","model":"Samsung G60SD"},"id-ffffffffffffffffffff":{"identityStatus":"edid-serial","serial":"SN100","model":"Samsung G60SD"}}}'
    Assert-True ($null -eq $findMethod.Invoke($null, [object[]]@($ambiguousConfig, $newRowObj, $detected.PSObject.BaseObject))) 'Ambiguous saved serial entries do not match'

    # Live ID already bound in monitors does not offer rebind.
    $alreadyBound = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"identityStatus":"edid-serial","serial":"SN100"},"id-eeeeeeeeeeeeeeeeeeee":{"identityStatus":"edid-serial","serial":"SN100"}}}'
    Assert-True ($null -eq $findMethod.Invoke($null, [object[]]@($alreadyBound, $newRowObj, $detected.PSObject.BaseObject))) 'Already-bound live ID does not trigger serial rebind'

    # Saved ID that is currently detected does not match.
    $detectedWithOld = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    [void]$detectedWithOld.Add('id-eeeeeeeeeeeeeeeeeeee')
    [void]$detectedWithOld.Add('id-dddddddddddddddddddd')
    Assert-True ($null -eq $findMethod.Invoke($null, [object[]]@($uniqueConfig, $newRowObj, $detectedWithOld.PSObject.BaseObject))) 'Detected saved ID is not treated as missing'

    # Connection-fallback saved entry or non-edid-serial live row never matches.
    $fallbackSaved = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"identityStatus":"connection-fallback","serial":"SN100"}}}'
    Assert-True ($null -eq $findMethod.Invoke($null, [object[]]@($fallbackSaved, $newRowObj, $detected.PSObject.BaseObject))) 'Connection-fallback saved monitor never matches by serial'

    # RemapSavedMonitor populates UI controls while Loading = true and resets row calibration.
    $window = New-SetupWindow
    try {
        $existing = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-dddddddddddddddddddd":{"label":"Moved Left","identityStatus":"edid-serial","serial":"SN100","model":"Samsung G60SD","calibration":{"status":"verified","verifiedAt":"2026-01-01T00:00:00Z"}}},"profiles":{"this-pc":{"id-dddddddddddddddddddd":{"input":"0x05","brightness":45}},"other-pc":{"id-dddddddddddddddddddd":"displayport1"}}}'
        Set-Field $window 'existing' $existing
        Set-Field $window 'profileCalibrationStatus' 'verified'
        $monitor = ConvertFrom-TestJson '{"Position":"left","StableId":"id-eeeeeeeeeeeeeeeeeeee","IdentityStatus":"edid-serial","Model":"Samsung G60SD","Serial":"SN100","DevicePath":"path-new","CandidateInputs":{"HDMI (G60SD)":"0x05"},"MonitorLeft":0,"MonitorTop":0,"MonitorRight":1920,"MonitorBottom":1080}'
        [void](Invoke-Member $window 'AddRow' @($monitor, $existing))
        $row = ([Collections.IList](Get-Field $window 'rows'))[0]
        $rowType.GetField('CalibrationStatus', (Get-Flags)).SetValue($row, 'verified')
        $rowType.GetField('VerifiedAt', (Get-Flags)).SetValue($row, '2026-01-01T00:00:00Z')

        [void](Invoke-Member $window 'RemapSavedMonitor' @('id-dddddddddddddddddddd', 'id-eeeeeeeeeeeeeeeeeeee'))
        Assert-Equal ([string]$rowType.GetField('LabelBox', (Get-Flags)).GetValue($row).Text) 'Moved Left' 'RemapSavedMonitor copies saved label'
        Assert-Equal ([string]$rowType.GetField('ThisInput', (Get-Flags)).GetValue($row).Text) 'Candidate: HDMI (G60SD) [0x05]' 'RemapSavedMonitor formats candidate input in ThisInput'
        Assert-Equal ([string]$rowType.GetField('OtherInput', (Get-Flags)).GetValue($row).Text) 'DisplayPort 1' 'RemapSavedMonitor populates OtherInput'
        Assert-Equal ([string]$rowType.GetField('CalibrationStatus', (Get-Flags)).GetValue($row)) 'untested' 'RemapSavedMonitor resets row calibration status'
        Assert-True ($null -eq $rowType.GetField('VerifiedAt', (Get-Flags)).GetValue($row)) 'RemapSavedMonitor clears row verifiedAt'
        Assert-Equal ([string]$rowType.GetField('CalibrationLabel', (Get-Flags)).GetValue($row).Text) 'Untested' 'RemapSavedMonitor updates calibration label'
        Assert-True (-not [bool]$rowType.GetField('Loading', (Get-Flags)).GetValue($row)) 'RemapSavedMonitor restores Loading to false'
        Assert-Equal ([string](Get-Field $window 'profileCalibrationStatus')) 'verified' 'Loading=true suppresses InvalidateCalibration while copying controls'

        $built = Invoke-Build $window
        $builtThis = Get-Map (Get-Map $built 'profiles') 'this-pc'
        $scene = [Collections.Generic.Dictionary[string, object]]$builtThis['id-eeeeeeeeeeeeeeeeeeee']
        Assert-Equal ([string]$scene['input']) '0x05' 'Remapped scene input survives build'
        Assert-Equal ([int]$scene['brightness']) 45 'Remapped scene brightness survives build'
        Assert-Equal ([string]([Collections.Generic.Dictionary[string, object]](Get-Map $built 'monitors')['id-eeeeeeeeeeeeeeeeeeee'])['label']) 'Moved Left' 'Remapped label survives build'
    }
    finally { $window.Dispose() }
}

function Invoke-Schema2AndScene {
    $window = New-SetupWindow
    try {
        # Schema 2 without monitors map and without physical IDs falls back to position.
        $legacySchema2 = ConvertFrom-TestJson '{"schemaVersion":2,"profiles":{"this-pc":{"left":"hdmi1"},"other-pc":{"left":"displayport1"}}}'
        Set-Field $window 'existing' $legacySchema2
        $rowFallback = Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $legacySchema2
        $rowType = $rowFallback.GetType()
        Assert-Equal ([string]$rowType.GetField('ThisInput', (Get-Flags)).GetValue($rowFallback).Text) 'HDMI 1' 'Schema-2 config without monitors or physical IDs falls back to position (this-pc)'
        Assert-Equal ([string]$rowType.GetField('OtherInput', (Get-Flags)).GetValue($rowFallback).Text) 'DisplayPort 1' 'Schema-2 config without monitors or physical IDs falls back to position (other-pc)'

        # Schema 2 with monitors map does NOT fall back to position.
        [void](Invoke-Member $window 'ResetTable')
        $withMonitors = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-bbbbbbbbbbbbbbbbbbbb":{"label":"B"}},"profiles":{"this-pc":{"left":"hdmi1"},"other-pc":{"left":"displayport1"}}}'
        Set-Field $window 'existing' $withMonitors
        $rowWithMonitors = Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $withMonitors
        Assert-Equal ([string]$rowType.GetField('ThisInput', (Get-Flags)).GetValue($rowWithMonitors).Text) '' 'Schema-2 config with monitors map does not fall back to position'

        # Schema 2 without monitors map, but with a physical ID key, does NOT fall back to position.
        [void](Invoke-Member $window 'ResetTable')
        $withPhysicalId = ConvertFrom-TestJson '{"schemaVersion":2,"profiles":{"this-pc":{"id-bbbbbbbbbbbbbbbbbbbb":"hdmi2","left":"hdmi1"},"other-pc":{"id-bbbbbbbbbbbbbbbbbbbb":"displayport1","left":"displayport1"}}}'
        Set-Field $window 'existing' $withPhysicalId
        $rowWithId = Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $withPhysicalId
        Assert-Equal ([string]$rowType.GetField('ThisInput', (Get-Flags)).GetValue($rowWithId).Text) '' 'Schema-2 config with physical ID keys does not fall back to position'

        # M6: InputFromScene returns null when input is absent from a scene object.
        $inputFromScene = (Get-SetupType).GetMethod('InputFromScene', (Get-Flags))
        $sceneNoInput = ConvertFrom-TestJson '{"brightness":30,"volume":10}'
        Assert-True ($null -eq $inputFromScene.Invoke($null, [object[]]@($sceneNoInput))) 'InputFromScene returns null when input is absent'
        $sceneNullInput = ConvertFrom-TestJson '{"input":null,"brightness":30}'
        Assert-True ($null -eq $inputFromScene.Invoke($null, [object[]]@($sceneNullInput))) 'InputFromScene returns null when input is null'
        $sceneWithInput = ConvertFrom-TestJson '{"input":"0x05","brightness":30}'
        Assert-Equal ([string]$inputFromScene.Invoke($null, [object[]]@($sceneWithInput))) '0x05' 'InputFromScene extracts scene input when present'

        [void](Invoke-Member $window 'ResetTable')
        $noInputSceneCfg = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-aaaaaaaaaaaaaaaaaaaa":{"label":"A"}},"profiles":{"this-pc":{"id-aaaaaaaaaaaaaaaaaaaa":{"brightness":30}},"other-pc":{"id-aaaaaaaaaaaaaaaaaaaa":"hdmi1"}}}'
        Set-Field $window 'existing' $noInputSceneCfg
        $rowScene = Add-Monitor $window 'left' 'id-aaaaaaaaaaaaaaaaaaaa' $noInputSceneCfg
        Assert-Equal ([string]$rowType.GetField('ThisInput', (Get-Flags)).GetValue($rowScene).Text) '' 'Input-less scene renders empty input instead of Dictionary type name'
    }
    finally { $window.Dispose() }
}

function Invoke-InputQuotingAdmin {
    $setupType = Get-SetupType
    $quoteMethod = $setupType.GetMethod('Quote', (Get-Flags))
    Assert-Equal ([string]$quoteMethod.Invoke($null, [object[]]@('C:\Program Files\Monitor Tools\'))) '"C:\Program Files\Monitor Tools\\"' 'Quote doubles trailing backslash'
    Assert-Equal ([string]$quoteMethod.Invoke($null, [object[]]@('C:\dir\\'))) '"C:\dir\\\\"' 'Quote doubles multiple trailing backslashes'
    Assert-Equal ([string]$quoteMethod.Invoke($null, [object[]]@('say "hi"'))) '"say \"hi\""' 'Quote escapes embedded quotes'
    Assert-Equal ([string]$quoteMethod.Invoke($null, [object[]]@('trail\"'))) '"trail\\\""' 'Quote doubles backslashes before embedded quote'
    Assert-Equal ([string]$quoteMethod.Invoke($null, [object[]]@(''))) '""' 'Quote handles empty string'

    $shouldLaunch = $setupType.GetMethod('ShouldLaunchTrayAfterInstall', (Get-Flags))
    Assert-True (-not [bool]$shouldLaunch.Invoke($null, [object[]]@($true))) 'Elevated setup skips launching tray app'
    Assert-True ([bool]$shouldLaunch.Invoke($null, [object[]]@($false))) 'Standard-user setup allows launching tray app'
    $statusMethod = $setupType.GetMethod('InstallSuccessStatus', (Get-Flags))
    $elevatedText = [string]$statusMethod.Invoke($null, [object[]]@([int]0, [bool]$true))
    Assert-True ($elevatedText.Contains('Start Menu') -and $elevatedText.Contains('administrator')) "Elevated status explains Start Menu launch: $elevatedText"
    $normalText = [string]$statusMethod.Invoke($null, [object[]]@([int]0, [bool]$false))
    Assert-True (-not $normalText.Contains('administrator')) 'Standard-user status omits elevation warning'

    $window = New-SetupWindow
    try {
        $readInput = $setupType.GetMethod('ReadInput', (Get-Flags))
        $box = New-Object Windows.Forms.ComboBox
        try {
            foreach ($pair in @(
                @('17', '17'),
                @('015', '15'),
                @('0', '0'),
                @('255', '255'),
                @(' 0x05 ', '0x05'),
                @('0X1B', '0x1b'),
                @('dp1', 'displayport1'),
                @('HDMI 1', 'hdmi1'),
                @('HDMI (Samsung 0x05)', '0x05'),
                @('Candidate: HDMI (G60SD) [0x05]', '0x05')
            )) {
                $box.Text = $pair[0]
                $actual = [string]$readInput.Invoke($window, [object[]]@($box.PSObject.BaseObject, 'left'))
                Assert-Equal $actual $pair[1] "ReadInput accepts '$($pair[0])'"
            }
            foreach ($bad in @('+15', '-1', '0015', '256', '0x100', '', '   ', '1.5', ([string][char]0x0661 + [char]0x0665))) {
                $box.Text = $bad
                $threw = $false
                try { [void]$readInput.Invoke($window, [object[]]@($box.PSObject.BaseObject, 'left')) }
                catch { $threw = $true }
                Assert-True $threw "ReadInput rejects '$bad'"
            }
        }
        finally { $box.Dispose() }
    }
    finally { $window.Dispose() }
}

function Invoke-Scenario {
    switch ($Scenario) {
        'unreadable' { Invoke-Unreadable }
        'config-precedence' { Invoke-ConfigPrecedence }
        'undetected' { Invoke-Undetected }
        'rebind' { Invoke-Rebind }
        'legacy-positions' { Invoke-LegacyPositions }
        'hotkeys' { Invoke-Hotkeys }
        'snapshot' { Invoke-Snapshot }
        'detect-snapshot' { Invoke-DetectSnapshot }
        'serial-rebind' { Invoke-SerialRebind }
        'schema2-scene' { Invoke-Schema2AndScene }
        'input-quoting-admin' { Invoke-InputQuotingAdmin }
        default { throw "Unknown setup scenario '$Scenario'." }
    }
}

if (-not [string]::IsNullOrWhiteSpace($Scenario)) {
    try { Invoke-Scenario; Write-Output "PASS: setup $Scenario"; exit 0 }
    catch { [Console]::Error.WriteLine($_.Exception.ToString()); exit 1 }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-setup-behavior-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
try {
    $compiler = @(
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($null -eq $compiler) { throw 'The Windows .NET Framework C# compiler was not found.' }
    $setupLibrary = Join-Path $testRoot 'SetupBehavior.dll'
    & $compiler /nologo /target:library /optimize+ "/out:$setupLibrary" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll (Join-Path $repoRoot 'installer\Setup.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Could not compile the setup behavior fixture.' }

    $failures = New-Object Collections.Generic.List[string]
    $hostPath = (Get-Process -Id $PID).Path
    $quote = { param([string]$Value) '"' + $Value.Replace('"', '\"') + '"' }
    foreach ($name in @('undetected', 'rebind', 'legacy-positions', 'hotkeys', 'snapshot', 'detect-snapshot', 'unreadable', 'config-precedence', 'serial-rebind', 'schema2-scene', 'input-quoting-admin')) {
        $workRoot = Join-Path $testRoot $name
        [void][IO.Directory]::CreateDirectory($workRoot)
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File ' + (& $quote $PSCommandPath) + ' -Scenario ' + (& $quote $name) +
            ' -SetupAssembly ' + (& $quote $setupLibrary) + ' -WorkRoot ' + (& $quote $workRoot)
        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = $hostPath; $start.Arguments = $arguments; $start.UseShellExecute = $false; $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        $outTask = $process.StandardOutput.ReadToEndAsync(); $errorTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(45000)) {
            try { $process.Kill() } catch { }
            $failures.Add("$name timed out; an unexpected modal dialog may be open.")
        }
        else {
            $outTask.Wait(); $errorTask.Wait()
            if ($process.ExitCode -ne 0) { $failures.Add("$name failed: $($errorTask.Result.Trim())") }
            else { Write-Output $outTask.Result.Trim() }
        }
        $process.Dispose()
    }
    if ($failures.Count -gt 0) { throw "Setup behavior failures:`n$($failures -join "`n")" }
    Write-Output 'All setup behavior tests passed.'
}
finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notmatch '^monitor-tools-setup-behavior-[0-9a-f]{32}$') {
        throw 'Refusing to remove a path outside this test run.'
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
}
