# Behavioral tests for the WinForms profile editor and setup configuration builder.
# Each scenario runs in a bounded STA child so an unexpected modal dialog cannot hang CI.
[CmdletBinding()]
param(
    [string]$Scenario,
    [string]$TrayAssembly,
    [string]$SetupAssembly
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

function Get-Flags {
    return [Reflection.BindingFlags]'Instance,Public,NonPublic'
}

function Get-Map {
    param([Collections.Generic.Dictionary[string, object]]$Parent, [string]$Name)
    return [Collections.Generic.Dictionary[string, object]]$Parent[$Name]
}

function ConvertFrom-TestJson {
    param([string]$Json)
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    return [Collections.Generic.Dictionary[string, object]]$serializer.DeserializeObject($Json)
}

function New-Editor {
    param([string]$Json, [hashtable]$Labels, [string[]]$LiveMonitorIds = $null)
    $assembly = [Reflection.Assembly]::LoadFrom($TrayAssembly)
    $type = $assembly.GetType('ProfileEditor', $true)
    $config = ConvertFrom-TestJson $Json
    $labeler = [Func[string, string]]{ param($id) if ($Labels.ContainsKey($id)) { return [string]$Labels[$id] }; return $id }
    $hotkeys = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $config.GetEnumerator()) {
        if ([string]::Equals($entry.Key, 'hotkeys', [StringComparison]::OrdinalIgnoreCase) -and $entry.Value -is [Collections.Generic.Dictionary[string, object]]) {
            foreach ($pair in ([Collections.Generic.Dictionary[string, object]]$entry.Value).GetEnumerator()) {
                $hotkeys[[string]$pair.Key] = [string]$pair.Value
            }
        }
    }
    if ($null -ne $LiveMonitorIds) {
        $constructor = $type.GetConstructors((Get-Flags)) | Where-Object { $_.GetParameters().Count -eq 4 } | Select-Object -First 1
        $arguments = [object[]]@(
            $config.PSObject.BaseObject,
            $labeler.PSObject.BaseObject,
            $hotkeys.PSObject.BaseObject,
            [string[]]$LiveMonitorIds
        )
        return $constructor.Invoke([Reflection.BindingFlags]::Default, $null, $arguments, $null)
    }
    $constructor = $type.GetConstructors((Get-Flags)) | Where-Object { $_.GetParameters().Count -eq 3 } | Select-Object -First 1
    $arguments = [object[]]@(
        $config.PSObject.BaseObject,
        $labeler.PSObject.BaseObject,
        $hotkeys.PSObject.BaseObject
    )
    return $constructor.Invoke([Reflection.BindingFlags]::Default, $null, $arguments, $null)
}

function Save-Editor {
    param($Editor)
    $method = $Editor.GetType().GetMethod('SaveClicked', (Get-Flags))
    [void]$method.Invoke($Editor, [object[]]@($null, [EventArgs]::Empty))
    $property = $Editor.GetType().GetProperty('Result', (Get-Flags))
    $result = $property.GetValue($Editor, $null)
    Assert-True ($null -ne $result) 'Profile editor did not produce a result.'
    return [Collections.Generic.Dictionary[string, object]]$result
}

function Get-EditorGrid {
    param($Editor)
    return [Windows.Forms.DataGridView]$Editor.GetType().GetField('grid', (Get-Flags)).GetValue($Editor)
}

function Invoke-EditorPreserve {
    $json = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left"}},"profiles":{"focus":{"id-a":{"input":"displayport1","brightness":42,"volume":17}}},"hotkeys":{"focus":"Ctrl+Alt+7"},"profileCalibration":{"status":"verified"}}'
    $editor = New-Editor $json @{ 'id-a' = 'Left' }
    try {
        $result = Save-Editor $editor
        $scene = Get-Map (Get-Map $result 'profiles') 'focus'
        $values = [Collections.Generic.Dictionary[string, object]]$scene['id-a']
        Assert-Equal ([string]$values['input']) 'displayport1' 'Scene input'
        Assert-Equal ([int]$values['brightness']) 42 'Scene brightness'
        Assert-Equal ([int]$values['volume']) 17 'Scene volume'
        Assert-Equal ([string](Get-Map $result 'hotkeys')['focus']) 'Ctrl+Alt+7' 'Profile hotkey'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorDuplicateLabels {
    $json = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Same"},"id-b":{"label":"Same"}},"profiles":{"focus":{"id-a":"displayport1","id-b":"hdmi1"}},"hotkeys":{}}'
    $editor = New-Editor $json @{ 'id-a' = 'Same'; 'id-b' = 'Same' }
    try {
        $result = Save-Editor $editor
        $focus = Get-Map (Get-Map $result 'profiles') 'focus'
        Assert-Equal $focus.Count 2 'Duplicate friendly labels must retain both assignments'
        Assert-Equal ([string]$focus['id-a']) 'displayport1' 'First duplicate label target'
        Assert-Equal ([string]$focus['id-b']) 'hdmi1' 'Second duplicate label target'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorLegacyTargets {
    $json = '{"profiles":{"legacy":{"left":"displayport1","right":"hdmi1"}},"hotkeys":{"legacy":"Ctrl+Alt+8"}}'
    $editor = New-Editor $json @{ 'left' = 'Left legacy'; 'right' = 'Right legacy' }
    try {
        $result = Save-Editor $editor
        $legacy = Get-Map (Get-Map $result 'profiles') 'legacy'
        Assert-Equal ([string]$legacy['left']) 'displayport1' 'Legacy left target'
        Assert-Equal ([string]$legacy['right']) 'hdmi1' 'Legacy right target'
    }
    finally { $editor.Dispose() }
}

# Runs the same validation as the Save button without its modal MessageBox. Returns @{ Error = <message or $null>; Result = <config or $null> }.
function Test-EditorBuild {
    param($Editor)
    $method = $Editor.GetType().GetMethod('TryBuildResult', (Get-Flags))
    $arguments = [object[]]@($null)
    $message = $method.Invoke($Editor, $arguments)
    return @{ Error = $message; Result = $arguments[0] }
}

function Add-EditorRow {
    param($Editor, [string]$Profile, [string]$Monitor = '', [string]$Port = '', [string]$Brightness = '', [string]$Volume = '', [string]$Hotkey = '')
    [void](Get-EditorGrid $Editor).Rows.Add([object[]]@($Profile, $Monitor, $Port, $Brightness, $Volume, $Hotkey))
}

function Get-EditorRow {
    param($Editor, [string]$Profile, [string]$Monitor)
    foreach ($row in (Get-EditorGrid $Editor).Rows) {
        if (-not $row.IsNewRow -and [string]$row.Cells[0].Value -eq $Profile -and [string]$row.Cells[1].Value -eq $Monitor) { return $row }
    }
    throw "No grid row for profile '$Profile' on '$Monitor'."
}

function Assert-Refused {
    param($Editor, [string[]]$Contains, [string]$Message)
    $outcome = Test-EditorBuild $Editor
    Assert-True ($null -ne $outcome.Error) "$Message -- the save was accepted."
    Assert-True ($null -eq $outcome.Result) "$Message -- a refused save must not produce a result."
    foreach ($fragment in $Contains) {
        Assert-True ($outcome.Error.Contains($fragment)) "$Message -- message '$($outcome.Error)' does not mention '$fragment'."
    }
}

function Assert-Accepted {
    param($Editor, [string]$Message)
    $outcome = Test-EditorBuild $Editor
    Assert-True ($null -eq $outcome.Error) "$Message -- refused with '$($outcome.Error)'."
    return [Collections.Generic.Dictionary[string, object]]$outcome.Result
}

$script:DeskLabels = @{ 'id-a' = 'Left'; 'id-b' = 'Right' }
function New-DeskEditor {
    param([string]$ProfileCalibration = '{"status":"verified","thisProfile":"this-pc","testProfile":"other-pc","verifiedAt":"2026-01-01T00:00:00Z"}', [string]$ExtraProfiles = '')
    $json = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left"},"id-b":{"label":"Right"}},"profiles":{"this-pc":{"id-a":"displayport1","id-b":"displayport2"},"other-pc":{"id-a":"hdmi1","id-b":"hdmi2"},"extra":{"id-a":{"input":"hdmi1","brightness":30}}' + $ExtraProfiles + '},"hotkeys":{"this-pc":"Ctrl+Alt+1","other-pc":"Ctrl+Alt+2","extra":"Ctrl+Alt+3"},"profileCalibration":' + $ProfileCalibration + '}'
    return New-Editor $json $script:DeskLabels
}

function Invoke-EditorBlankName {
    $editor = New-DeskEditor
    try {
        Add-EditorRow $editor -Profile '' -Monitor 'Left' -Port 'hdmi1'
        Assert-Refused $editor @('Row ', 'profile name') 'A blank profile name with other cells filled'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        Add-EditorRow $editor -Profile '' -Hotkey 'Ctrl+Alt+9'
        Assert-Refused $editor @('profile name') 'A blank profile name with only a hotkey'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        Add-EditorRow $editor
        [void](Assert-Accepted $editor 'A completely blank row is ignored')
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorMissingMonitor {
    $editor = New-DeskEditor
    try {
        Add-EditorRow $editor -Profile 'extra' -Port 'hdmi2'
        Assert-Refused $editor @('Row ', "'extra'", 'no monitor') 'Input without a monitor'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        Add-EditorRow $editor -Profile 'extra' -Brightness '10'
        Assert-Refused $editor @('no monitor') 'Brightness without a monitor'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        # A monitor with all three values blank is the documented "leave unchanged" case and is skipped silently.
        Add-EditorRow $editor -Profile 'extra' -Monitor 'Right'
        $result = Assert-Accepted $editor 'A monitor with blank values is skipped'
        Assert-Equal (Get-Map (Get-Map $result 'profiles') 'extra').Count 1 'The unchanged monitor must not become an assignment'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorEmptyProfile {
    $editor = New-DeskEditor
    try {
        Add-EditorRow $editor -Profile 'solo'
        Assert-Refused $editor @("'solo'", 'no monitor assignments') 'A profile that has only a name'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        # Rows that name a monitor but leave every value blank mean "leave every monitor unchanged": a valid, empty profile.
        Add-EditorRow $editor -Profile 'quiet' -Monitor 'Left'
        Add-EditorRow $editor -Profile 'quiet' -Monitor 'Right'
        $result = Assert-Accepted $editor 'A profile made only of unchanged monitor rows'
        $quiet = Get-Map (Get-Map $result 'profiles') 'quiet'
        Assert-Equal $quiet.Count 0 'The unchanged-only profile saves with no assignments'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorExistingEmptyProfile {
    # Both validators accept an empty profile and older builds could save one, so it must round-trip.
    $withMonitors = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left"}},"profiles":{"this-pc":{},"work":{"id-a":"hdmi1"}},"hotkeys":{}}'
    $editor = New-Editor $withMonitors @{ 'id-a' = 'Left' }
    try {
        (Get-EditorRow $editor 'work' 'Left').Cells[2].Value = 'displayport1'
        $result = Assert-Accepted $editor 'Editing another profile next to an existing empty one'
        $profiles = Get-Map $result 'profiles'
        Assert-Equal (Get-Map $profiles 'this-pc').Count 0 'The existing empty profile stays empty'
        Assert-Equal ([string]$profiles['work']['id-a']) 'displayport1' 'The edited profile is saved'
    }
    finally { $editor.Dispose() }
    # With no monitor anywhere the empty profile loads as a name-only row, which is allowed only because it already existed.
    $editor = New-Editor '{"schemaVersion":2,"profiles":{"this-pc":{}},"hotkeys":{}}' @{}
    try {
        $result = Assert-Accepted $editor 'An existing empty profile shown as a name-only row'
        Assert-Equal (Get-Map (Get-Map $result 'profiles') 'this-pc').Count 0 'The name-only existing profile stays empty'
        Add-EditorRow $editor -Profile 'fresh'
        Assert-Refused $editor @("'fresh'", 'no monitor assignments') 'A new name-only profile next to an existing empty one'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorBlankLabel {
    foreach ($blank in @('', '   ')) {
        $editor = New-Editor '{"schemaVersion":2,"monitors":{"id-a":{"label":""},"id-b":{"label":"Right"}},"profiles":{"work":{"id-a":"hdmi1","id-b":"hdmi2"}},"hotkeys":{}}' @{ 'id-a' = $blank; 'id-b' = 'Right' }
        try {
            $row = Get-EditorRow $editor 'work' 'id-a'
            Assert-Equal ([string]$row.Cells[1].Value) 'id-a' 'A blank label shows the monitor ID'
            $result = Assert-Accepted $editor 'A monitor with a blank label can be saved'
            $work = Get-Map (Get-Map $result 'profiles') 'work'
            Assert-Equal ([string]$work['id-a']) 'hdmi1' 'The blank-label monitor keeps its assignment'
            Assert-Equal $work.Count 2 'Both monitors keep their assignments'
            Add-EditorRow $editor -Profile 'second' -Monitor 'id-a' -Port 'displayport1'
            $result = Assert-Accepted $editor 'A blank-label monitor can be chosen for a new row'
            Assert-Equal ([string](Get-Map (Get-Map $result 'profiles') 'second')['id-a']) 'displayport1' 'The new row targets the blank-label monitor'
        }
        finally { $editor.Dispose() }
    }
}

function Invoke-EditorHotkeys {
    foreach ($bad in @('Ctrl+A+B', 'F5', 'banana', 'Ctrl+')) {
        $editor = New-DeskEditor
        try {
            (Get-EditorRow $editor 'this-pc' 'Left').Cells[5].Value = $bad
            Assert-Refused $editor @('not valid', "'this-pc'", $bad) "Unparseable hotkey '$bad'"
        }
        finally { $editor.Dispose() }
    }
    $editor = New-DeskEditor
    try {
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[5].Value = 'ctrl + ALT + 7'
        $result = Assert-Accepted $editor 'A hotkey the tray can register'
        Assert-Equal ([string](Get-Map $result 'hotkeys')['this-pc']) 'ctrl + ALT + 7' 'The hotkey text is saved as typed'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        # Same combination, different case, spacing, and modifier order.
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[5].Value = 'Ctrl+Alt+2'
        Assert-Refused $editor @("'this-pc'", "'other-pc'", 'hotkey') 'Duplicate hotkeys'
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[5].Value = 'alt + CTRL + 2'
        Assert-Refused $editor @("'this-pc'", "'other-pc'") 'Duplicate hotkeys differing only in case, spacing, and modifier order'
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[5].Value = 'Ctrl+Shift+2'
        [void](Assert-Accepted $editor 'A different modifier set is a different combination')
    }
    finally { $editor.Dispose() }
}

function Assert-CalibrationKept {
    param($Result, [string]$Message)
    $record = Get-Map $Result 'profileCalibration'
    Assert-Equal ([string]$record['status']) 'verified' "$Message keeps the calibration status"
    Assert-Equal ([string]$record['verifiedAt']) '2026-01-01T00:00:00Z' "$Message keeps the verification time"
}

function Assert-CalibrationReset {
    param($Result, [string]$Message)
    $record = Get-Map $Result 'profileCalibration'
    Assert-Equal ([string]$record['status']) 'untested' "$Message resets the calibration status"
    Assert-True ($null -eq $record['verifiedAt']) "$Message clears the verification time"
}

function Invoke-EditorCalibrationKept {
    $editor = New-DeskEditor
    try {
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[5].Value = 'Ctrl+Alt+5'
        $result = Assert-Accepted $editor 'Hotkey-only edit'
        Assert-Equal ([string](Get-Map $result 'hotkeys')['this-pc']) 'Ctrl+Alt+5' 'The hotkey edit is saved'
        Assert-CalibrationKept $result 'A hotkey-only edit'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        (Get-EditorRow $editor 'extra' 'Left').Cells[3].Value = '31'
        Assert-CalibrationKept (Assert-Accepted $editor 'Unrelated profile edit') 'An edit to an unrelated profile'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        # Re-entering identical values (even through a different text form) is not a change.
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[2].Value = 'DisplayPort1'
        (Get-EditorRow $editor 'extra' 'Left').Cells[3].Value = '030'
        Assert-CalibrationKept (Assert-Accepted $editor 'Equivalent values') 'Re-entering equivalent values'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor '{"status":"verified","thisProfile":"desk-a","testProfile":"desk-b","verifiedAt":"2026-01-01T00:00:00Z"}' ',"desk-a":{"id-a":"displayport1"},"desk-b":{"id-a":"hdmi1"}'
    try {
        # The record names desk-a and desk-b, so this-pc and other-pc are unrelated to it.
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[2].Value = 'hdmi2'
        Assert-CalibrationKept (Assert-Accepted $editor 'Edit outside the named profiles') 'Editing a profile the record does not name'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorCalibrationReset {
    $editor = New-DeskEditor
    try {
        (Get-EditorRow $editor 'this-pc' 'Left').Cells[2].Value = 'hdmi2'
        Assert-CalibrationReset (Assert-Accepted $editor 'Input change') 'Changing an input of the tested profile'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        (Get-EditorRow $editor 'other-pc' 'Right').Cells[4].Value = '10'
        Assert-CalibrationReset (Assert-Accepted $editor 'Volume added') 'Adding a volume to the other profile'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        $row = Get-EditorRow $editor 'other-pc' 'Right'
        (Get-EditorGrid $editor).Rows.Remove($row)
        Assert-CalibrationReset (Assert-Accepted $editor 'Assignment removed') 'Removing one monitor assignment'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor
    try {
        $grid = Get-EditorGrid $editor
        foreach ($row in @($grid.Rows | Where-Object { -not $_.IsNewRow -and [string]$_.Cells[0].Value -eq 'other-pc' })) { $grid.Rows.Remove($row) }
        $result = Assert-Accepted $editor 'Profile removed'
        Assert-True (-not (Get-Map $result 'profiles').ContainsKey('other-pc')) 'The profile is gone from the saved configuration'
        Assert-CalibrationReset $result 'Removing a whole profile'
    }
    finally { $editor.Dispose() }
    $editor = New-DeskEditor '{"status":"verified","thisProfile":"desk-a","testProfile":"desk-b","verifiedAt":"2026-01-01T00:00:00Z"}' ',"desk-a":{"id-a":"displayport1"},"desk-b":{"id-a":"hdmi1"}'
    try {
        (Get-EditorRow $editor 'desk-b' 'Left').Cells[2].Value = 'hdmi2'
        Assert-CalibrationReset (Assert-Accepted $editor 'Named profile edit') 'Changing a profile named by the record'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorInvalidatesCalibration {
    $json = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left","calibration":{"status":"verified","thisInput":"displayport1","otherInput":"hdmi1","verifiedAt":"2026-01-01T00:00:00Z"}}},"profiles":{"this-pc":{"id-a":"displayport1"},"other-pc":{"id-a":"hdmi1"}},"hotkeys":{},"profileCalibration":{"status":"verified","thisProfile":"this-pc","testProfile":"other-pc","verifiedAt":"2026-01-01T00:00:00Z"}}'
    $editor = New-Editor $json @{ 'id-a' = 'Left' }
    try {
        $grid = Get-EditorGrid $editor
        $grid.Rows[0].Cells[2].Value = 'hdmi1'
        $result = Save-Editor $editor
        $profileCalibration = Get-Map $result 'profileCalibration'
        $monitor = Get-Map (Get-Map $result 'monitors') 'id-a'
        $monitorCalibration = Get-Map $monitor 'calibration'
        Assert-Equal ([string]$profileCalibration['status']) 'untested' 'Profile edit invalidates full-profile calibration'
        Assert-Equal ([string]$monitorCalibration['status']) 'untested' 'Profile edit invalidates monitor calibration'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorNoSettingsHotkeys {
    $withoutSettings = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left"}},"profiles":{"focus":{"id-a":"hdmi1"}},"hotkeys":{"focus":"Ctrl+Alt+1"}}'
    $editor = New-Editor $withoutSettings @{ 'id-a' = 'Left' }
    try {
        $result = Assert-Accepted $editor 'Config without settings saves cleanly'
        Assert-True (-not $result.ContainsKey('settings')) 'BuildResult must not create an empty settings object when absent'
        Assert-Equal ([string](Get-Map $result 'hotkeys')['focus']) 'Ctrl+Alt+1' 'Top-level hotkeys must be written'
    }
    finally { $editor.Dispose() }

    $withLegacy = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left"}},"profiles":{"focus":{"id-a":"hdmi1"}},"settings":{"startAtLogin":true,"hotkeys":{"focus":"Ctrl+Alt+2"}},"hotkeys":{"focus":"Ctrl+Alt+1"}}'
    $editor = New-Editor $withLegacy @{ 'id-a' = 'Left' }
    try {
        $result = Assert-Accepted $editor 'Config with legacy settings.hotkeys saves cleanly'
        $settings = Get-Map $result 'settings'
        Assert-True (-not $settings.ContainsKey('hotkeys')) 'BuildResult must remove legacy settings.hotkeys'
        Assert-True ([bool]$settings['startAtLogin']) 'Unrelated settings entries must remain intact'
        Assert-Equal ([string](Get-Map $result 'hotkeys')['focus']) 'Ctrl+Alt+1' 'Top-level hotkeys must remain canonical'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorCaseInsensitiveJson {
    $mixed = '{"SCHEMAVERSION":2,"MONITORS":{"ID-A":{"LABEL":"Left"}},"PROFILES":{"FOCUS":{"ID-A":{"INPUT":"hdmi1","BRIGHTNESS":30,"VOLUME":20}}},"HOTKEYS":{"FOCUS":"Ctrl+Alt+6"}}'
    $editor = New-Editor $mixed @{ 'id-a' = 'Left' }
    try {
        $row = Get-EditorRow $editor 'FOCUS' 'Left'
        Assert-Equal ([string]$row.Cells[2].Value) 'hdmi1' 'Case-insensitive scene input loaded'
        Assert-Equal ([string]$row.Cells[3].Value) '30' 'Case-insensitive scene brightness loaded'
        Assert-Equal ([string]$row.Cells[4].Value) '20' 'Case-insensitive scene volume loaded'
        Assert-Equal ([string]$row.Cells[5].Value) 'Ctrl+Alt+6' 'Case-insensitive hotkey loaded'
        $result = Assert-Accepted $editor 'Case-insensitive JSON round-trips cleanly'
        $focus = Get-Map (Get-Map $result 'profiles') 'focus'
        $scene = [Collections.Generic.Dictionary[string, object]]$focus['id-a']
        Assert-Equal ([string]$scene['INPUT']) 'hdmi1' 'Returned dictionaries must be case-insensitive'
        Assert-Equal ([int]$scene['BRIGHTNESS']) 30 'Returned scene brightness must be accessible case-insensitively'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorLiveInventoryIds {
    $json = '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left"}},"profiles":{"focus":{"id-a":"hdmi1"}},"hotkeys":{}}'
    $editor = New-Editor $json @{ 'id-a' = 'Left'; 'id-live-only' = 'Live Display' } @('id-live-only')
    try {
        $monitorColumn = [Windows.Forms.DataGridViewComboBoxColumn](Get-EditorGrid $editor).Columns[1]
        Assert-True ($monitorColumn.Items.Contains('Live Display')) 'Live inventory monitor ID must appear in the editor Monitor dropdown'
        Add-EditorRow $editor -Profile 'extra' -Monitor 'Live Display' -Port 'displayport1'
        $result = Assert-Accepted $editor 'Row referencing a live inventory monitor ID must save cleanly'
        $extra = Get-Map (Get-Map $result 'profiles') 'extra'
        Assert-Equal ([string]$extra['id-live-only']) 'displayport1' 'Saved profile must map the live monitor ID'
    }
    finally { $editor.Dispose() }
}

function Invoke-EditorStrictPercentage {
    foreach ($bad in @('+50', '-1', '1.5', '101')) {
        $editor = New-DeskEditor
        try {
            (Get-EditorRow $editor 'extra' 'Left').Cells[3].Value = $bad
            Assert-Refused $editor @('Brightness must be 0-100.') "Brightness '$bad' must be rejected"
        }
        finally { $editor.Dispose() }

        $editor = New-DeskEditor
        try {
            (Get-EditorRow $editor 'extra' 'Left').Cells[4].Value = $bad
            Assert-Refused $editor @('Volume must be 0-100.') "Volume '$bad' must be rejected"
        }
        finally { $editor.Dispose() }
    }
}

function New-SetupWindow {
    $assembly = [Reflection.Assembly]::LoadFrom($SetupAssembly)
    $type = $assembly.GetType('SetupWindow', $true)
    $constructor = $type.GetConstructors((Get-Flags)) | Where-Object { $_.GetParameters().Count -eq 2 } | Select-Object -First 1
    $staging = Join-Path ([IO.Path]::GetTempPath()) 'monitor-tools-interface-behavior'
    return $constructor.Invoke([Reflection.BindingFlags]::Default, $null, [object[]]@([string]$staging, [bool]$true), $null)
}

function Invoke-SetupPreserve {
    $window = New-SetupWindow
    try {
        [void]$window.GetType().GetMethod('PreparePreview', (Get-Flags)).Invoke($window, @())
        $json = '{"schemaVersion":2,"computers":{"this-pc":"Twingo","other-pc":"Work"},"monitors":{"id-left":{"label":"Left","identityStatus":"edid-serial","model":"Samsung","serial":"S1","devicePath":"preview","calibration":{"status":"verified","thisInput":"displayport1","otherInput":"0x05","verifiedAt":"2026-01-01T00:00:00Z"}}},"profiles":{"this-pc":{"id-left":{"input":"displayport1","brightness":44,"volume":18}},"other-pc":{"id-left":{"input":"0x05","brightness":55}},"split":{"id-left":{"input":"hdmi1","brightness":66}}},"hotkeys":{"split":"Ctrl+Alt+9"},"settings":{"startAtLogin":false}}'
        $existing = ConvertFrom-TestJson $json
        $window.GetType().GetField('existing', (Get-Flags)).SetValue($window, $existing)
        $result = [Collections.Generic.Dictionary[string, object]]$window.GetType().GetMethod('BuildConfiguration', (Get-Flags)).Invoke($window, @())
        $profiles = Get-Map $result 'profiles'
        Assert-True ($profiles.ContainsKey('split')) 'Setup preserves custom profiles'
        $split = [Collections.Generic.Dictionary[string, object]](Get-Map $profiles 'split')['id-left']
        Assert-Equal ([int]$split['brightness']) 66 'Setup preserves custom scene values'
        Assert-Equal ([string](Get-Map $result 'hotkeys')['split']) 'Ctrl+Alt+9' 'Setup preserves custom hotkeys'
        $thisScene = [Collections.Generic.Dictionary[string, object]](Get-Map $profiles 'this-pc')['id-left']
        Assert-Equal ([int]$thisScene['brightness']) 44 'Setup preserves brightness while updating input'
        Assert-Equal ([int]$thisScene['volume']) 18 'Setup preserves volume while updating input'
    }
    finally { $window.Dispose() }
}

function Invoke-SetupIdentityChange {
    $window = New-SetupWindow
    try {
        $saved = ConvertFrom-TestJson '{"schemaVersion":2,"monitors":{"id-a":{"label":"Left","identityStatus":"edid-serial","model":"Samsung","serial":"S1","devicePath":"old-path","calibration":{"status":"verified","thisInput":"displayport1","otherInput":"hdmi1","verifiedAt":"2026-01-01T00:00:00Z"}}},"profiles":{"this-pc":{"id-a":"displayport1"},"other-pc":{"id-a":"hdmi1"}}}'
        $type = $window.GetType(); $type.GetField('existing', (Get-Flags)).SetValue($window, $saved)
        $addRow = $type.GetMethod('AddRow', (Get-Flags)); $reset = $type.GetMethod('ResetTable', (Get-Flags)); $rowsField = $type.GetField('rows', (Get-Flags))
        $liveChanged = ConvertFrom-TestJson '{"Position":"left","StableId":"id-a","IdentityStatus":"edid-serial","Model":"Samsung","Serial":"S1","DevicePath":"new-path","MonitorLeft":0,"MonitorTop":0,"MonitorRight":1920,"MonitorBottom":1080}'
        [void]$addRow.Invoke($window, [object[]]@($liveChanged, $saved))
        $rows = [Collections.IList]$rowsField.GetValue($window)
        Assert-Equal ([string]$rows[0].GetType().GetField('CalibrationStatus', (Get-Flags)).GetValue($rows[0])) 'untested' 'Changed device path invalidates calibration'
        [void]$reset.Invoke($window, @())
        $liveSame = ConvertFrom-TestJson '{"Position":"left","StableId":"id-a","IdentityStatus":"edid-serial","Model":"Samsung","Serial":"S1","DevicePath":"old-path","MonitorLeft":0,"MonitorTop":0,"MonitorRight":1920,"MonitorBottom":1080}'
        [void]$addRow.Invoke($window, [object[]]@($liveSame, $saved))
        $rows = [Collections.IList]$rowsField.GetValue($window)
        Assert-Equal ([string]$rows[0].GetType().GetField('CalibrationStatus', (Get-Flags)).GetValue($rows[0])) 'verified' 'Unchanged identity retains calibration'
    }
    finally { $window.Dispose() }
}

function Invoke-Scenario {
    switch ($Scenario) {
        'editor-preserve' { Invoke-EditorPreserve }
        'editor-duplicates' { Invoke-EditorDuplicateLabels }
        'editor-legacy' { Invoke-EditorLegacyTargets }
        'editor-invalidate' { Invoke-EditorInvalidatesCalibration }
        'editor-blank-name' { Invoke-EditorBlankName }
        'editor-missing-monitor' { Invoke-EditorMissingMonitor }
        'editor-empty-profile' { Invoke-EditorEmptyProfile }
        'editor-existing-empty' { Invoke-EditorExistingEmptyProfile }
        'editor-blank-label' { Invoke-EditorBlankLabel }
        'editor-hotkeys' { Invoke-EditorHotkeys }
        'editor-calibration-kept' { Invoke-EditorCalibrationKept }
        'editor-calibration-reset' { Invoke-EditorCalibrationReset }
        'editor-no-settings-hotkeys' { Invoke-EditorNoSettingsHotkeys }
        'editor-case-insensitive-json' { Invoke-EditorCaseInsensitiveJson }
        'editor-live-inventory-ids' { Invoke-EditorLiveInventoryIds }
        'editor-strict-percentage' { Invoke-EditorStrictPercentage }
        'setup-preserve' { Invoke-SetupPreserve }
        'setup-identity' { Invoke-SetupIdentityChange }
        default { throw "Unknown interface scenario '$Scenario'." }
    }
}

if (-not [string]::IsNullOrWhiteSpace($Scenario)) {
    try { Invoke-Scenario; Write-Output "PASS: $Scenario"; exit 0 }
    catch { [Console]::Error.WriteLine($_.Exception.ToString()); exit 1 }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-interface-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
try {
    $compiler = @(
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),
        (Join-Path ([Environment]::GetFolderPath('Windows')) 'Microsoft.NET\Framework\v4.0.30319\csc.exe')
    ) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if ($null -eq $compiler) { throw 'The Windows .NET Framework C# compiler was not found.' }
    $trayLibrary = Join-Path $testRoot 'TrayBehavior.dll'
    $setupLibrary = Join-Path $testRoot 'SetupBehavior.dll'
    & $compiler /nologo /target:library /optimize+ "/out:$trayLibrary" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll (Join-Path $repoRoot 'app\Tray.cs') (Join-Path $repoRoot 'app\WorkerClient.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Could not compile the tray behavior fixture.' }
    & $compiler /nologo /target:library /optimize+ "/out:$setupLibrary" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll /reference:System.Web.Extensions.dll /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll (Join-Path $repoRoot 'installer\Setup.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Could not compile the setup behavior fixture.' }

    $failures = New-Object Collections.Generic.List[string]
    foreach ($name in @('editor-preserve', 'editor-duplicates', 'editor-legacy', 'editor-invalidate', 'editor-blank-name', 'editor-missing-monitor', 'editor-empty-profile', 'editor-existing-empty', 'editor-blank-label', 'editor-hotkeys', 'editor-calibration-kept', 'editor-calibration-reset', 'editor-no-settings-hotkeys', 'editor-case-insensitive-json', 'editor-live-inventory-ids', 'editor-strict-percentage', 'setup-preserve', 'setup-identity')) {
        $stdout = Join-Path $testRoot "$name.out"; $stderr = Join-Path $testRoot "$name.err"
        $hostPath = (Get-Process -Id $PID).Path
        $quote = { param([string]$Value) '"' + $Value.Replace('"', '\"') + '"' }
        $arguments = '-NoProfile -STA -ExecutionPolicy Bypass -File ' + (& $quote $PSCommandPath) + ' -Scenario ' + (& $quote $name) +
            ' -TrayAssembly ' + (& $quote $trayLibrary) + ' -SetupAssembly ' + (& $quote $setupLibrary)
        $start = New-Object Diagnostics.ProcessStartInfo
        $start.FileName = $hostPath; $start.Arguments = $arguments; $start.UseShellExecute = $false; $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        $outTask = $process.StandardOutput.ReadToEndAsync(); $errorTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(8000)) {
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
    if ($failures.Count -gt 0) { throw "Interface behavior failures:`n$($failures -join "`n")" }
    Write-Output 'All interface behavior tests passed.'
}
finally {
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or (Split-Path -Leaf $resolved) -notmatch '^monitor-tools-interface-[0-9a-f]{32}$') {
        throw 'Refusing to remove a path outside this test run.'
    }
    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
}
