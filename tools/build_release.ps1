# Makes dist\ScriptWatch-for-Roblox-<version>-windows.zip. Uses only what Windows has.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\build_release.ps1          test build
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\build_release.ps1 -Final   for publishing
# -Final stops while a download link is still missing.
# This file must stay ASCII only.
param([string]$OutDir, [switch]$Final)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$source = [IO.Path]::GetDirectoryName($PSScriptRoot)
if (-not $OutDir) { $OutDir = "$source\dist" }
$OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)

# name inside the zip -> file in this folder
$files = @(
    @('Start Script Watch.cmd', 'Start Script Watch.cmd'),
    @('Read me first.txt', 'Read me first.txt'),
    @('LICENSE.txt', 'LICENSE'),
    @('app/ScriptWatch.ps1', 'app\ScriptWatch.ps1'),
    @('app/ScriptWatch.lua', 'app\ScriptWatch.lua'))

function Find-Version([string]$File, [string]$Pattern) {
    $match = [regex]::Match([IO.File]::ReadAllText("$source\$File"), $Pattern)
    if (-not $match.Success) { throw "No version found in $File" }
    $match.Groups[1].Value
}
$version = Find-Version 'app\ScriptWatch.ps1' "\`$script:Version = '([0-9.]+)'"
foreach ($pair in @(@('app\ScriptWatch.lua', 'local VERSION = "([0-9.]+)"'), @('Start Script Watch.cmd', 'set "SW_VERSION=([0-9.]+)"'))) {
    $other = Find-Version $pair[0] $pair[1]
    if ($other -cne $version) { throw "$($pair[0]) is version $other, the program is version $version" }
}

# The two places that need the download link.
$missing = @()
if ([IO.File]::ReadAllText("$source\app\ScriptWatch.lua") -notmatch '(?m)^local HELPER_URL = "https://') {
    $missing += 'app\ScriptWatch.lua (the line "local HELPER_URL")'
}
if ([IO.File]::ReadAllText("$source\store-listing.md").Contains('[DOWNLOAD-LINK]')) {
    $missing += 'store-listing.md (the text in square brackets)'
}
if ($Final -and $missing.Count -gt 0) {
    Write-Host 'Not built. Add the download link in:'
    foreach ($m in $missing) { Write-Host "  $m" }
    exit 1
}

[void][IO.Directory]::CreateDirectory($OutDir)
$zipPath = "$OutDir\ScriptWatch-for-Roblox-$version-windows.zip"
if ([IO.File]::Exists($zipPath)) { [IO.File]::Delete($zipPath) }
$zip = [IO.Compression.ZipFile]::Open($zipPath, 'Create')
try {
    foreach ($file in $files) {
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, "$source\$($file[1])", "ScriptWatch/$($file[0])")
    }
}
finally { $zip.Dispose() }
$hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes($zipPath)))
Write-Host "Built $zipPath"
if ($missing.Count -gt 0) { Write-Host 'This is a TEST build. The download link is not added yet.' }
Write-Host "SHA-256 $($hash.Replace('-', '').ToLowerInvariant())"
