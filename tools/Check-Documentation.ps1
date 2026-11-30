# Checks Markdown files for broken relative links/anchors, unbalanced code fences, and invalid JSON examples.
# Read-only: it touches no hardware and writes no files.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$files = @(Get-ChildItem -LiteralPath $repo -Filter '*.md' -File)
foreach ($folder in @('docs', 'examples', 'tests')) {
    $path = Join-Path $repo $folder
    if ([IO.Directory]::Exists($path)) { $files += @(Get-ChildItem -LiteralPath $path -Filter '*.md' -File -Recurse) }
}
$links = 0
$jsonExamples = 0
foreach ($file in $files) {
    $content = [IO.File]::ReadAllText($file.FullName)
    if ([regex]::Matches($content, '(?m)^```').Count % 2) { throw "Unbalanced code fences: $($file.FullName)" }
    foreach ($match in [regex]::Matches($content, '\[[^\]]+\]\(([^)]+)\)')) {
        $target = $match.Groups[1].Value
        if ($target -match '^[a-z]+://') { continue }
        $parts = $target.Split('#', 2)
        $path = if ($parts[0]) { [IO.Path]::GetFullPath((Join-Path $file.DirectoryName $parts[0])) } else { $file.FullName }
        if (-not [IO.File]::Exists($path) -and -not [IO.Directory]::Exists($path)) { throw "Broken relative link in $($file.Name): $target" }
        if ($parts.Count -gt 1 -and $parts[1]) {
            $anchors = @([regex]::Matches([IO.File]::ReadAllText($path), '(?m)^#{1,6}\s+(.+?)\r?$') | ForEach-Object {
                ($_.Groups[1].Value.Trim().ToLowerInvariant() -replace '[^\p{L}\p{Nd}\s_-]', '') -replace '\s', '-'
            })
            if ($anchors -notcontains $parts[1]) { throw "Broken heading link in $($file.Name): $target" }
        }
        $links++
    }
    foreach ($match in [regex]::Matches($content, '(?s)```json\s*\r?\n(.*?)```')) {
        $null = $match.Groups[1].Value | ConvertFrom-Json
        $jsonExamples++
    }
}
Write-Output "PASS: $($files.Count) Markdown files, $links relative links/anchors, code fences, and $jsonExamples JSON example(s)."
