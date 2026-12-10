# Run with Windows PowerShell 5.1 after Build-Setup.ps1, from a repository checkout.
param([string]$ExecutablePath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ExecutablePath)) { $ExecutablePath = Join-Path $repo 'dist\Setup.exe' }
$ExecutablePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ExecutablePath)
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('monitor-tools-exe-test-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
$window = $null
try {
    foreach ($name in @('Install.ps1', 'Setup.cmd', 'Run-Profile.ps1', 'This-PC.cmd', 'Other-PC.cmd',
        'Switch-To-This-PC.cmd', 'Switch-To-Other-PC.cmd', 'README.md', 'Repair.ps1', 'Uninstall.ps1',
        'MonitorTools.Common.ps1', 'VERSION')) {
        Copy-Item -LiteralPath (Join-Path $repo $name) -Destination (Join-Path $testRoot $name)
    }
    Copy-Item -LiteralPath (Join-Path $repo 'installer\Detect-Monitors.ps1') -Destination $testRoot
    Set-Content -LiteralPath (Join-Path $testRoot 'Install-ProfileHotkeys.ps1') -Value 'throw "Hotkeys must be disabled in this smoke test."'
    $rawSwitchSource = Get-Content -LiteralPath (Join-Path $repo 'Switch-MonitorInput.ps1') -Raw
    if (-not $rawSwitchSource.Contains('public static class DdcCiNativeV3') -or -not $rawSwitchSource.Contains('public static class MonitorIdentityNativeV1')) {
        throw 'Mock injection markers changed; refusing to run executable tests.'
    }
    $switchSource = $rawSwitchSource.
        Replace('DdcCiNativeV3', 'MockDdcCiForTests').
        Replace('MonitorIdentityNativeV1', 'MockMonitorIdentityForTests')
    if ($switchSource.Contains('DdcCiNativeV3') -or $switchSource.Contains('MonitorIdentityNativeV1')) { throw 'Mock injection was incomplete; refusing to run executable tests.' }
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($switchSource, [ref]$tokens, [ref]$errors)
    $nativeString = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value.Contains('public static class MockDdcCiForTests')
    }, $true)
    if ($null -eq $nativeString) { throw 'Mock injection failed.' }
    $switchSource = $switchSource.Replace($nativeString.Value, (Get-Content -LiteralPath (Join-Path $repo 'tests\MockDdcCi.cs') -Raw))
    $switchSource = $switchSource.Replace('function Get-PrimaryInputName {', '[MockDdcCiForTests]::Reset(2)' + [Environment]::NewLine + 'function Get-PrimaryInputName {')
    [IO.File]::WriteAllText((Join-Path $testRoot 'Switch-MonitorInput.ps1'), $switchSource)

    Add-Type -AssemblyName System.Windows.Forms
    $assembly = [Reflection.Assembly]::LoadFrom($ExecutablePath)
    $windowType = $assembly.GetType('SetupWindow')
    $flags = [Reflection.BindingFlags]'Instance,NonPublic'
    $constructor = $windowType.GetConstructor($flags, $null, [type[]]@([string], [bool]), $null)
    $window = $constructor.Invoke([object[]]@([string]$testRoot, $true))
    $runScript = $windowType.GetMethod('RunScript', $flags)
    $output = $runScript.Invoke($window, [object[]]@('Detect-Monitors.ps1', ''))
    $monitors = ConvertFrom-Json -InputObject $output
    if ($monitors.Count -ne 2 -or $monitors[0].Position -ne 'left') { throw "Executable detection bridge returned an unexpected inventory: $output" }

    $installedPath = Join-Path $testRoot 'Installed Files'
    $configuration = Join-Path $repo 'examples\two-monitors.json'
    $arguments = '-Unattended -ConfigurationFile "' + $configuration + '" -InstallDirectory "' + $installedPath + '" -SkipRegistration'
    [void]$runScript.Invoke($window, [object[]]@('Install.ps1', $arguments))
    if (-not (Test-Path -LiteralPath (Join-Path ($installedPath + '.data') 'monitor-profiles.json'))) { throw 'Executable installation bridge did not save separate profiles.' }

    $readInput = $windowType.GetMethod('ReadInput', $flags)
    $box = New-Object Windows.Forms.ComboBox
    try {
        foreach ($pair in @(@('HDMI 1', 'hdmi1'), @('HDMI (Samsung 0x05)', '0x05'), @('0x05', '0x05'), @('17', '17'), @('dp1', 'displayport1'))) {
            $box.Text = $pair[0]
            $actual = $readInput.Invoke($window, [object[]]@($box.PSObject.BaseObject, 'left'))
            if ($actual -ne $pair[1]) { throw 'Executable input conversion failed.' }
        }
        foreach ($badInput in @('+15', '0015', '256', '0x100')) {
            $box.Text = $badInput
            $threw = $false
            try { [void]$readInput.Invoke($window, [object[]]@($box.PSObject.BaseObject, 'left')) }
            catch { $threw = $true }
            if (-not $threw) { throw "Executable ReadInput unexpectedly accepted '$badInput'." }
        }
    }
    finally { $box.Dispose() }

    Add-Type -AssemblyName System.Web.Extensions
    $serializer = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $inputFromScene = $windowType.GetMethod('InputFromScene', [Reflection.BindingFlags]'Static,NonPublic')
    if ($null -eq $inputFromScene) { throw 'InputFromScene method was not found on SetupWindow.' }
    $sceneWithoutInput = $serializer.DeserializeObject('{"brightness": 30}')
    $sceneInput = $inputFromScene.Invoke($null, [object[]]@($sceneWithoutInput))
    if ($null -ne $sceneInput) { throw "Expected InputFromScene to return null for an input-less scene, received '$sceneInput'." }
    $sceneWithInput = $serializer.DeserializeObject('{"input": "0x05", "brightness": 30}')
    $resolvedSceneInput = $inputFromScene.Invoke($null, [object[]]@($sceneWithInput))
    if ($resolvedSceneInput -cne '0x05') { throw "Expected InputFromScene to extract '0x05', received '$resolvedSceneInput'." }
    'PASS: executable detection, installation bridge, paths with spaces, and input conversion (mock hardware).'
}
finally {
    if ($null -ne $window) { $window.Dispose() }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temporaryRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (-not $resolved.StartsWith($temporaryRoot, [StringComparison]::OrdinalIgnoreCase) -or
        (Split-Path -Leaf $resolved) -notmatch '^monitor-tools-exe-test-[0-9a-f]{32}$') { throw 'Unexpected cleanup path.' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
