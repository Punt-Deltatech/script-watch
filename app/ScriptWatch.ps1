# Script Watch for Roblox Studio: the helper program.
# Keeps your Roblox game's scripts and files on this PC in step. MIT License.
# Not made by or affiliated with Roblox.
#
# It runs on Windows PowerShell 5.1, which Windows already has. It needs no admin rights,
# downloads nothing, and listens only on 127.0.0.1 (this PC).
#
#   powershell -File ScriptWatch.ps1                 start (the .cmd file does this)
#   powershell -File ScriptWatch.ps1 status [-Json]  what differs right now
#   powershell -File ScriptWatch.ps1 version
#
# This file must stay ASCII only.
param(
    [Parameter(Position = 0)][string]$Command = 'start',
    [switch]$Json,
    [string]$Root,
    [int]$Port = 0,
    [string]$LauncherVersion,
    [int]$TestSettle = -1,     # for the tests: seconds to use for every settle time
    [string]$TestOpenLog       # for the tests: write folder names here instead of opening them
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$script:Version = '1.1.1'
$script:Protocol = 2
$script:DefaultPort = 34875
$script:StaleAfter = 15       # seconds without a report before Studio counts as gone
$script:Settle = 15           # seconds a script must be unchanged before it is copied to a file
$script:SaveSettle = 1.5      # seconds a file must be unchanged before it is sent
$script:DeleteSettle = 8      # seconds a file must stay missing before Studio's copy is removed
$script:MaxDeletes = 5        # more removals than this at once need your choice
$script:MaxSource = 199999    # Studio's limit for one script, in characters
$script:PushBytes = 400000    # most script text in one reply
$script:MaxBody = 16MB        # largest request that is read

if ($TestSettle -ge 0) {
    $script:Settle = $TestSettle
    $script:SaveSettle = $TestSettle
    $script:DeleteSettle = $TestSettle
}

# Dates and numbers must look the same on every PC (for example with the Thai calendar).
$script:Invariant = [Globalization.CultureInfo]::InvariantCulture
[Threading.Thread]::CurrentThread.CurrentCulture = $script:Invariant

Add-Type -AssemblyName System.Web
Add-Type -AssemblyName System.Web.Extensions

$script:Utf8 = New-Object Text.UTF8Encoding($false, $false)       # no BOM
$script:Utf8Strict = New-Object Text.UTF8Encoding($false, $true)  # no BOM, throws on bad text
$script:Latin1 = [Text.Encoding]::GetEncoding(28591)              # one byte is one character
$script:Ordinal = [StringComparer]::Ordinal
$script:Sha = [Security.Cryptography.SHA256]::Create()
$script:Nul = [string][char]0
$script:ClockOffset = 0.0
$script:OpenLog = $TestOpenLog

# Studio location -> folder name inside a game's folder.
$script:Roots = @(
    @{ Location = @('ReplicatedStorage'); Folder = 'ReplicatedStorage' }
    @{ Location = @('ReplicatedFirst'); Folder = 'ReplicatedFirst' }
    @{ Location = @('ServerScriptService'); Folder = 'ServerScriptService' }
    @{ Location = @('ServerStorage'); Folder = 'ServerStorage' }
    @{ Location = @('StarterPlayer', 'StarterPlayerScripts'); Folder = 'StarterPlayerScripts' }
    @{ Location = @('StarterPlayer', 'StarterCharacterScripts'); Folder = 'StarterCharacterScripts' }
    @{ Location = @('StarterGui'); Folder = 'StarterGui' }
)

# File ending for each kind of script. The same names as Roblox's Script Sync.
# The plain ".luau" is last, because it also ends all the others.
$script:Suffixes = @(
    @{ Class = 'Script'; Context = 'Server'; Suffix = '.server.luau' }
    @{ Class = 'Script'; Context = 'Client'; Suffix = '.client.luau' }
    @{ Class = 'Script'; Context = 'Legacy'; Suffix = '.legacy.luau' }
    @{ Class = 'LocalScript'; Context = $null; Suffix = '.local.luau' }
    @{ Class = 'ModuleScript'; Context = $null; Suffix = '.luau' }
)

$script:Labels = @{
    studio_changed = 'Changed in Studio'
    studio_new     = 'Only in Studio'
    studio_deleted = 'Removed in Studio'
    local_changed  = 'Changed in your file'
    local_new      = 'Only in your files'
    local_deleted  = 'File removed'
    conflict       = 'Changed in Studio and in your file'
}

$script:BadChars = New-Object Text.RegularExpressions.Regex('[<>:"/\\|?*\x00-\x1f\x7f]')
$script:Reserved = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($n in 'CON', 'PRN', 'AUX', 'NUL', 'CONIN$', 'CONOUT$') { [void]$script:Reserved.Add($n) }
foreach ($p in 'COM', 'LPT') {
    foreach ($d in @('0', '1', '2', '3', '4', '5', '6', '7', '8', '9', [string][char]0xB9, [string][char]0xB2, [string][char]0xB3)) {
        [void]$script:Reserved.Add($p + $d)
    }
}

# ---------------------------------------------------------------- small helpers

function New-SwDict { , (New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)) }
function New-SwSet { , (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)) }
function New-SwList { , (New-Object 'Collections.Generic.List[object]') }

function Get-SwNow {
    ([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds + $script:ClockOffset
}

function Write-SwLog([string]$Text) {
    Write-Host ('[' + [DateTime]::Now.ToString('HH:mm:ss', $script:Invariant) + '] ' + $Text)
}

# A mistake the person can fix, or a plain "no" for the plugin.
function New-SwError([string]$Code, [string]$Message) {
    $e = New-Object InvalidOperationException($Message)
    $e.Data['code'] = $Code
    $e
}

# ---------------------------------------------------------------- JSON

# ConvertFrom-Json changes letter case rules, dates and one-item lists, so it is not used.
function New-SwSerializer {
    $s = New-Object Web.Script.Serialization.JavaScriptSerializer
    $s.MaxJsonLength = [int]::MaxValue
    $s.RecursionLimit = 64
    , $s
}
$script:Serializer = New-SwSerializer

function ConvertFrom-SwJson([string]$Text) {
    , $script:Serializer.DeserializeObject($Text)
}

function Add-SwJson([Text.StringBuilder]$Out, $Value) {
    if ($null -eq $Value) { [void]$Out.Append('null') }
    elseif ($Value -is [string]) { [void]$Out.Append([Web.HttpUtility]::JavaScriptStringEncode($Value, $true)) }
    elseif ($Value -is [bool]) { [void]$Out.Append($(if ($Value) { 'true' } else { 'false' })) }
    elseif ($Value -is [Collections.IDictionary] -or $Value -is [Collections.Generic.IDictionary[string, object]]) {
        [void]$Out.Append('{')
        $first = $true
        foreach ($key in @($Value.Keys)) {
            if (-not $first) { [void]$Out.Append(',') }
            $first = $false
            [void]$Out.Append([Web.HttpUtility]::JavaScriptStringEncode([string]$key, $true)).Append(':')
            Add-SwJson $Out $Value[$key]
        }
        [void]$Out.Append('}')
    }
    elseif ($Value -is [Collections.IEnumerable]) {
        [void]$Out.Append('[')
        $first = $true
        foreach ($item in $Value) {
            if (-not $first) { [void]$Out.Append(',') }
            $first = $false
            Add-SwJson $Out $item
        }
        [void]$Out.Append(']')
    }
    else { [void]$Out.Append(([IFormattable]$Value).ToString($null, $script:Invariant)) }
}

function ConvertTo-SwJson($Value) {
    $out = New-Object Text.StringBuilder
    Add-SwJson $out $Value
    $out.ToString()
}

# ---------------------------------------------------------------- files and paths

# True if $Name can be one file or folder name on Windows.
function Test-SwSegment([string]$Name) {
    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -gt 120) { return $false }
    if ($script:BadChars.IsMatch($Name) -or $Name.EndsWith('.') -or $Name.EndsWith(' ')) { return $false }
    foreach ($c in $Name.ToCharArray()) {
        if ([char]::IsSurrogate($c)) {
            try { [void]$script:Utf8Strict.GetByteCount($Name) } catch { return $false }
            break
        }
    }
    return -not $script:Reserved.Contains($Name.Split('.')[0].TrimEnd())
}

# Two names with the same fold are one file on Windows.
function Get-SwFold([string]$Text) {
    try { $Text = $Text.Normalize([Text.NormalizationForm]::FormC) } catch { }
    $Text.ToUpperInvariant()
}

# True if this file or folder is a symbolic link or a junction. (Cloud folders such as
# OneDrive use a similar flag, so the link type is checked too.)
function Test-SwLink([string]$Path) {
    try { $attributes = [IO.File]::GetAttributes($Path) }
    catch [IO.FileNotFoundException] { return $false }
    catch [IO.DirectoryNotFoundException] { return $false }
    if (($attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) { return $false }
    $type = (Get-Item -LiteralPath $Path -Force).LinkType
    return ($type -eq 'SymbolicLink' -or $type -eq 'Junction')
}

# $Base\$Rel, after checking that it cannot lead anywhere else.
function Get-SwInside([string]$Base, [string]$Rel) {
    $path = $Base
    foreach ($part in $Rel.Split('/')) {
        if ($part -eq '' -or $part -eq '.' -or $part -eq '..' -or $script:BadChars.IsMatch($part)) {
            throw (New-SwError 'path' "unsafe path: $Rel")
        }
        $path = $path + '\' + $part
        if (Test-SwLink $path) { throw (New-SwError 'path' "a link is in the way: $Rel") }
    }
    $path
}

# Writes a new file beside the old one, then swaps them, so a half written file is never seen.
function Write-SwBytes([string]$Path, [byte[]]$Bytes) {
    $folder = [IO.Path]::GetDirectoryName($Path)
    [void][IO.Directory]::CreateDirectory($folder)
    $temp = $folder + '\.sw-' + [Guid]::NewGuid().ToString('N').Substring(0, 12) + '.tmp'
    try {
        [IO.File]::WriteAllBytes($temp, $Bytes)
        for ($attempt = 1; ; $attempt++) {
            try {
                if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
                else { [IO.File]::Move($temp, $Path) }
                return
            }
            catch {
                # Windows refuses the swap while another program has the file open.
                if ($attempt -ge 20) { throw }
                Start-Sleep -Milliseconds 50
            }
        }
    }
    finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

# Hash of the content, with Windows line endings counted the same as others.
function Get-SwHash([byte[]]$Bytes) {
    $text = $script:Latin1.GetString($Bytes)
    if ($text.IndexOf("`r`n", [StringComparison]::Ordinal) -ge 0) {
        $Bytes = $script:Latin1.GetBytes($text.Replace("`r`n", "`n"))
    }
    [BitConverter]::ToString($script:Sha.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant()
}

function Get-SwTextHash([string]$Text) { Get-SwHash ($script:Utf8Strict.GetBytes($Text)) }

function Get-SwFileHash([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $null }
    Get-SwHash ([IO.File]::ReadAllBytes($Path))
}

function Read-SwJson([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $null }
    try { $value = $script:Serializer.DeserializeObject($script:Utf8.GetString([IO.File]::ReadAllBytes($Path)).TrimStart([char]0xFEFF)) }
    catch { throw (New-SwError 'damaged' "This file is damaged: $Path") }
    , $value
}

function Write-SwJson([string]$Path, $Value) {
    Write-SwBytes $Path ($script:Utf8.GetBytes((ConvertTo-SwJson $Value)))
}

# ---------------------------------------------------------------- game folders
# Games\<place name>\ holds one place's files. .script-watch\place.json ties it to its PlaceId.

function New-SwGame([string]$Folder) {
    @{ Folder = $Folder; Name = [IO.Path]::GetFileName($Folder); Data = $Folder + '\.script-watch' }
}

# All game folders: @{ Games = @(...); Damaged = @(names) }
function Get-SwGames([string]$RootDir) {
    $games = New-SwList
    $damaged = New-SwList
    $top = $RootDir + '\Games'
    if ([IO.Directory]::Exists($top)) {
        if (Test-SwLink $top) { throw (New-SwError 'link' 'The Games folder is a link. Use a real folder.') }
        foreach ($folder in [IO.Directory]::GetDirectories($top)) {
            $game = New-SwGame $folder
            if ((Test-SwLink $folder) -or (Test-SwLink $game.Data)) { continue }
            try {
                $info = Read-SwJson ($game.Data + '\place.json')
                if ($null -eq $info) { continue }
                $game.PlaceId = [long]$info['placeId']
                if ($game.PlaceId -le 0) { throw 'bad id' }
                $game.PlaceName = [string]$info['placeName']
                $games.Add($game)
            }
            catch { $damaged.Add($game.Name) }
        }
    }
    @{ Games = $games; Damaged = $damaged }
}

# The folder of one place, or $null. Found by its id file, never by its name.
function Find-SwGame([string]$RootDir, [long]$PlaceId) {
    $all = Get-SwGames $RootDir
    $found = New-SwList
    foreach ($game in $all.Games) { if ($game.PlaceId -eq $PlaceId) { $found.Add($game) } }
    if ($found.Count -gt 1) {
        $names = @(foreach ($g in $found) { $g.Name }) -join '" and "'
        throw (New-SwError 'folders' "Two folders in Games belong to this game: `"$names`". Move one of them out of Games.")
    }
    if ($found.Count -eq 1) { return $found[0] }
    if ($all.Damaged.Count -gt 0) {
        throw (New-SwError 'folders' "A folder in Games has a damaged place file: `"$($all.Damaged[0])`". Move that folder out of Games.")
    }
    return $null
}

function Get-SwNewFolderName([string]$RootDir, [string]$PlaceName, [long]$PlaceId) {
    $name = [regex]::Replace([string]$PlaceName, '\.rbxlx?\s*$', '', 'IgnoreCase')
    $name = $script:BadChars.Replace($name, ' ')
    $name = [regex]::Replace($name, '\s+', ' ').Trim(' ', '.')
    if ($name.Length -gt 50) {
        $cut = 50
        if ([char]::IsHighSurrogate($name[$cut - 1])) { $cut = 49 }
        $name = $name.Substring(0, $cut).Trim(' ', '.')
    }
    if (-not (Test-SwSegment $name)) { $name = 'Game ' + $PlaceId.ToString($script:Invariant) }
    $taken = New-SwSet
    $top = $RootDir + '\Games'
    if ([IO.Directory]::Exists($top)) {
        foreach ($entry in [IO.Directory]::GetFileSystemEntries($top)) {
            [void]$taken.Add((Get-SwFold ([IO.Path]::GetFileName($entry))))
        }
    }
    $result = $name
    for ($n = 2; $taken.Contains((Get-SwFold $result)); $n++) { $result = "$name ($n)" }
    $result
}

function New-SwGameFolder([string]$RootDir, [long]$PlaceId, [string]$PlaceName) {
    $top = $RootDir + '\Games'
    [void][IO.Directory]::CreateDirectory($top)
    $lock = Lock-SwFolder $top
    try {
        $game = Find-SwGame $RootDir $PlaceId
        if ($null -ne $game) { return $game }
        $game = New-SwGame ($top + '\' + (Get-SwNewFolderName $RootDir $PlaceName $PlaceId))
        [void][IO.Directory]::CreateDirectory($game.Data)
        Write-SwJson ($game.Data + '\place.json') @{ placeId = $PlaceId; placeName = $PlaceName }
        $game.PlaceId = $PlaceId
        $game.PlaceName = $PlaceName
        return $game
    }
    finally { $lock.Dispose() }
}

# Stops two copies of the helper from writing the same folder at once.
function Lock-SwFolder([string]$Folder) {
    for ($attempt = 1; ; $attempt++) {
        try { return New-Object IO.FileStream(($Folder + '\lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
        catch {
            if ($attempt -ge 100) { throw (New-SwError 'busy' 'The folder is busy. Try again.') }
            Start-Sleep -Milliseconds 100
        }
    }
}

# ---------------------------------------------------------------- names and scripts

function Get-SwRootOf($Path) {
    $best = $null
    foreach ($root in $script:Roots) {
        $location = $root.Location
        if ($Path.Count -le $location.Count) { continue }
        $same = $true
        for ($i = 0; $i -lt $location.Count; $i++) {
            if ($Path[$i] -cne $location[$i]) { $same = $false; break }
        }
        if ($same -and ($null -eq $best -or $location.Count -gt $best.Location.Count)) { $best = $root }
    }
    $best
}

$script:Targets = New-SwDict

# File -> @{ Path; Class; Context; Key }, or $null if it has no place in Studio.
function Get-SwTarget([string]$Rel) {
    $known = $null
    if ($script:Targets.TryGetValue($Rel, [ref]$known)) { return $known }
    $result = $null
    $parts = $Rel.Split('/')
    $root = $null
    foreach ($r in $script:Roots) { if ($r.Folder -ceq $parts[0]) { $root = $r; break } }
    $ok = ($null -ne $root) -and ($parts.Length -ge 2)
    if ($ok) {
        for ($i = 1; $i -lt $parts.Length; $i++) { if (-not (Test-SwSegment $parts[$i])) { $ok = $false; break } }
    }
    if ($ok) {
        $last = $parts[$parts.Length - 1]
        $ok = $last.EndsWith('.luau', [StringComparison]::Ordinal) -and
            -not $last.EndsWith('.plugin.luau', [StringComparison]::Ordinal)
    }
    if ($ok) {
        foreach ($kind in $script:Suffixes) {
            if ($last.EndsWith($kind.Suffix, [StringComparison]::Ordinal)) { break }
        }
        $names = New-Object 'Collections.Generic.List[string]'
        for ($i = 1; $i -lt $parts.Length - 1; $i++) { $names.Add($parts[$i]) }
        $stem = $last.Substring(0, $last.Length - $kind.Suffix.Length)
        if ($stem -cne 'init') { $names.Add($stem) }
        if ($names.Count -gt 0 -and $names[$names.Count - 1] -ne '') {
            $path = New-Object 'Collections.Generic.List[string]'
            $path.AddRange([string[]]$root.Location)
            $path.AddRange($names)
            $back = Get-SwRootOf $path
            if ($null -ne $back -and $back.Folder -ceq $root.Folder) {
                $result = @{ Path = $path.ToArray(); Class = $kind.Class; Context = $kind.Context; Key = [string]::Join($script:Nul, $path) }
            }
        }
    }
    $script:Targets[$Rel] = $result
    $result
}

# Studio scripts -> @{ Files; Problems; BlockedRels; BlockedPaths }.
# A blocked file or path is left alone on both sides. It never counts as removed.
function Get-SwMap($Entries) {
    $parents = New-SwSet
    $counts = New-SwDict
    foreach ($e in $Entries) {
        $path = $e['path']
        $key = $path[0]
        for ($i = 1; $i -lt $path.Count; $i++) {
            [void]$parents.Add($key)
            $key = $key + $script:Nul + $path[$i]
        }
        $e['key'] = $key
        if ($counts.ContainsKey($key)) { $counts[$key]++ } else { $counts[$key] = 1 }
    }
    $files = New-SwDict
    $problems = New-SwList
    $seen = New-SwSet
    $blockedRels = New-SwSet
    $blockedPaths = New-SwSet
    foreach ($e in $Entries) {
        $path = $e['path']
        $root = Get-SwRootOf $path
        if ($null -eq $root) { continue }
        $why = $null
        $rel = $null
        $names = New-Object 'Collections.Generic.List[string]'
        for ($i = $root.Location.Count; $i -lt $path.Count; $i++) {
            if (-not (Test-SwSegment $path[$i])) { $why = 'its name cannot be used as a file name. Rename it' }
            $names.Add($path[$i])
        }
        $context = $null
        if ($e['class'] -ceq 'Script') { $context = $e['runContext'] }
        $suffix = $null
        foreach ($kind in $script:Suffixes) {
            if ($kind.Class -ceq $e['class'] -and $kind.Context -ceq $context) { $suffix = $kind.Suffix; break }
        }
        if ($null -eq $why -and $null -eq $suffix) { $why = "its RunContext ($context) is not supported" }
        if ($null -eq $why) {
            $rel = $root.Folder + '/' + [string]::Join('/', $names)
            if ($parents.Contains($e['key'])) { $rel += '/init' }
            $rel += $suffix
            $target = Get-SwTarget $rel
            if ($null -eq $target -or $target.Key -cne $e['key'] -or $target.Class -cne $e['class'] -or $target.Context -cne $context) {
                $why = 'a file with this name would be read back as another script. Rename it'
            }
            elseif ($counts[$e['key']] -gt 1) { $why = 'two scripts here have the same name. Rename one' }
        }
        if ($null -eq $why) { $files[$rel] = $e; continue }
        $text = [string]::Join('.', [string[]]$path) + ': ' + $why
        if ($seen.Add($text)) { $problems.Add($text) }
        [void]$blockedPaths.Add($e['key'])
        if ($null -ne $rel) { [void]$blockedRels.Add($rel) }
    }
    @{ Files = $files; Problems = $problems; BlockedRels = $blockedRels; BlockedPaths = $blockedPaths }
}

# The .luau files of a game: @{ Found (rel -> full path); Skipped (prefixes); Problems }
function Get-SwScan($Game) {
    $found = New-SwDict
    $skipped = New-SwList
    $problems = New-SwList
    $stack = New-Object Collections.Stack
    foreach ($root in $script:Roots) {
        $top = $Game.Folder + '\' + $root.Folder
        if (-not [IO.Directory]::Exists($top)) {
            if ([IO.File]::Exists($top)) { $skipped.Add($root.Folder + '/') }
            continue
        }
        $stack.Push(@($top, ($root.Folder + '/')))
    }
    while ($stack.Count -gt 0) {
        $here, $prefix = $stack.Pop()
        try {
            if (Test-SwLink $here) {
                $skipped.Add($prefix)
                $problems.Add($prefix.TrimEnd('/') + ': linked folders are not synced')
                continue
            }
            $entries = [IO.Directory]::GetFileSystemEntries($here)
        }
        catch {
            # Files that cannot be listed are not removed files.
            $skipped.Add($prefix)
            $problems.Add($prefix.TrimEnd('/') + ': this folder cannot be read')
            continue
        }
        foreach ($full in $entries) {
            $name = $full.Substring($here.Length + 1)
            $rel = $prefix + $name
            try {
                if ([IO.Directory]::Exists($full)) {
                    $stack.Push(@($full, ($rel + '/')))
                    continue
                }
                if (-not $name.EndsWith('.luau', [StringComparison]::OrdinalIgnoreCase)) { continue }
                if (-not $name.EndsWith('.luau', [StringComparison]::Ordinal) -or (Test-SwLink $full)) {
                    $skipped.Add($rel)
                    $problems.Add($rel + ': not synced (a link, or .luau is not in small letters)')
                }
                elseif ($null -eq (Get-SwTarget $rel)) { $problems.Add($rel + ': this file has no place in Studio') }
                else { $found[$rel] = $full }
            }
            catch {
                $skipped.Add($rel)
                $problems.Add($rel + ': cannot be read')
            }
        }
    }
    @{ Found = $found; Skipped = $skipped; Problems = $problems }
}

# What differs between the last report from Studio and the files. Writes nothing.
# @{ Diff (rel -> state, sorted); Base (to remember); Problems; Blocked; FileHashes; Scan }
function Compare-SwGame($Game, $State) {
    $files = $State['files']
    $blockedRels = New-SwSet
    foreach ($r in $State['blockedRels']) { [void]$blockedRels.Add($r) }
    $blockedPaths = New-SwSet
    foreach ($r in $State['blockedPaths']) { [void]$blockedPaths.Add($r) }
    $scan = Get-SwScan $Game
    $local = $scan.Found
    $base = Read-SwBase $Game

    # Names that differ only in capital letters are one file on Windows.
    $spellings = New-SwDict
    foreach ($set in @($local.Keys, $files.Keys)) {
        foreach ($rel in $set) {
            $prefix = $null
            foreach ($part in $rel.Split('/')) {
                if ($null -eq $prefix) { $prefix = $part } else { $prefix = $prefix + '/' + $part }
                $fold = Get-SwFold $prefix
                if (-not $spellings.ContainsKey($fold)) { $spellings[$fold] = $prefix }
                elseif ($spellings[$fold] -is [string]) {
                    if ($spellings[$fold] -cne $prefix) {
                        $both = New-SwSet
                        [void]$both.Add($spellings[$fold])
                        [void]$both.Add($prefix)
                        $spellings[$fold] = $both
                    }
                }
                else { [void]$spellings[$fold].Add($prefix) }
            }
        }
    }
    $clashes = New-SwSet
    $problems = New-SwList
    $problems.AddRange($scan.Problems)
    foreach ($fold in $spellings.Keys) {
        if ($spellings[$fold] -isnot [string]) {
            [void]$clashes.Add($fold)
            $problems.Add('these names differ only in capital letters, rename one: ' + (@($spellings[$fold]) -join ' and '))
        }
    }
    $skippedFolds = New-SwList
    foreach ($s in $scan.Skipped) { $skippedFolds.Add((Get-SwFold $s)) }

    $all = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($set in @($local.Keys, $files.Keys, $base.Keys)) { foreach ($rel in $set) { [void]$all.Add($rel) } }

    $diff = New-Object 'Collections.Generic.SortedDictionary[string,string]' ([StringComparer]::Ordinal)
    $newBase = New-SwDict
    foreach ($k in $base.Keys) { $newBase[$k] = $base[$k] }
    $blocked = New-SwSet
    $fileHashes = New-SwDict

    foreach ($rel in $all) {
        $target = Get-SwTarget $rel
        $skip = ($null -eq $target) -or $blockedRels.Contains($rel) -or $blockedPaths.Contains($target.Key)
        if (-not $skip -and $clashes.Count -gt 0) {
            $prefix = $null
            foreach ($part in $rel.Split('/')) {
                if ($null -eq $prefix) { $prefix = $part } else { $prefix = $prefix + '/' + $part }
                if ($clashes.Contains((Get-SwFold $prefix))) { $skip = $true; break }
            }
        }
        if (-not $skip -and $skippedFolds.Count -gt 0) {
            $key = Get-SwFold $rel
            foreach ($s in $skippedFolds) {
                if ($key -ceq $s -or ($s.EndsWith('/') -and $key.StartsWith($s, [StringComparison]::Ordinal))) { $skip = $true; break }
            }
        }
        if ($skip) { [void]$blocked.Add($rel); continue }

        $mine = $null
        if ($local.ContainsKey($rel)) {
            try { $mine = Get-SwFileHash $local[$rel] }
            catch {
                $problems.Add($rel + ': this file cannot be read')
                [void]$blocked.Add($rel)
                continue
            }
        }
        $theirs = $null
        if ($files.ContainsKey($rel)) { $theirs = $files[$rel]['hash'] }
        $was = $null
        if ($base.ContainsKey($rel)) { $was = $base[$rel] }
        $fileHashes[$rel] = $mine

        if ($mine -ceq $theirs) {
            if ($null -eq $mine) { [void]$newBase.Remove($rel) } else { $newBase[$rel] = $mine }
        }
        elseif ($mine -ceq $was) {
            if ($null -eq $mine) { $diff[$rel] = 'studio_new' }
            elseif ($null -eq $theirs) { $diff[$rel] = 'studio_deleted' }
            else { $diff[$rel] = 'studio_changed' }
        }
        elseif ($theirs -ceq $was) {
            if ($null -eq $theirs) { $diff[$rel] = 'local_new' }
            elseif ($null -eq $mine) { $diff[$rel] = 'local_deleted' }
            else { $diff[$rel] = 'local_changed' }
        }
        else { $diff[$rel] = 'conflict' }
    }
    @{ Diff = $diff; Base = $newBase; OldBase = $base; Problems = $problems; Blocked = $blocked; FileHashes = $fileHashes; Scan = $scan }
}

function Save-SwBase($Game, $Base, $Old) {
    $same = ($null -ne $Old) -and ($Base.Count -eq $Old.Count)
    if ($same) {
        foreach ($k in $Base.Keys) {
            if (-not $Old.ContainsKey($k) -or $Old[$k] -cne $Base[$k]) { $same = $false; break }
        }
    }
    if (-not $same) { Write-SwJson ($Game.Data + '\base.json') $Base }
}

# Saves a copy before something is replaced. Never writes over an older copy.
function Backup-SwCopy($Game, [string]$Tag, [string]$Rel, [byte[]]$Bytes) {
    $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss', $script:Invariant)
    for ($n = 1; $n -lt 1000; $n++) {
        $name = "$stamp-$Tag"
        if ($n -gt 1) { $name += "-$n" }
        $target = Get-SwInside $Game.Data "backup/$name/$Rel"
        if (-not [IO.File]::Exists($target)) {
            Write-SwBytes $target $Bytes
            return
        }
    }
    throw (New-SwError 'backup' 'too many backups in one second')
}

# Makes the file match Studio: writes it, or removes it if Studio has no such script.
# $Base is updated in memory. The caller saves it.
function Set-SwFromStudio($Game, [string]$Rel, $Entry, $Base) {
    $target = Get-SwInside $Game.Folder $Rel
    if ([IO.File]::Exists($target)) { Backup-SwCopy $Game 'file' $Rel ([IO.File]::ReadAllBytes($target)) }
    if ($null -ne $Entry) {
        Write-SwBytes $target ($script:Utf8Strict.GetBytes($Entry['source']))
        $Base[$Rel] = $Entry['hash']
    }
    else {
        if ([IO.File]::Exists($target)) { [IO.File]::Delete($target) }
        [void]$Base.Remove($Rel)
    }
}

function Read-SwBase($Game) {
    $base = New-SwDict
    $stored = Read-SwJson ($Game.Data + '\base.json')
    if ($null -ne $stored) { foreach ($k in $stored.Keys) { $base[$k] = [string]$stored[$k] } }
    , $base
}

# "today 14:05" or "3 Jan 14:05": when a file was last saved.
function Get-SwSavedText([string]$Path) {
    try { $when = [IO.File]::GetLastWriteTime($Path) } catch { return '' }
    $now = [DateTime]::Now
    if ($when.Date -eq $now.Date) { return 'today ' + $when.ToString('HH:mm', $script:Invariant) }
    if ($when.Year -eq $now.Year) { return $when.ToString('d MMM HH:mm', $script:Invariant) }
    $when.ToString('d MMM yyyy', $script:Invariant)
}

function Get-SwScriptName([string]$Rel) {
    $target = Get-SwTarget $Rel
    if ($null -eq $target) { return $Rel }
    $target.Path[$target.Path.Length - 1]
}

function Add-SwAction($Session, [string]$Text) {
    $Session.Actions.Add($Text)
    while ($Session.Actions.Count -gt 6) { $Session.Actions.RemoveAt(0) }
    Write-SwLog $Text
}

function Write-SwOnce($Session, [string]$Text) {
    if ($Session.Said.Add($Text)) { Write-SwLog $Text }
}

# ---------------------------------------------------------------- files -> Studio

# What to write into Studio: @{ Ops (list of @{ Op; After }); Notes (rel -> why not) }
function Get-SwPushPlan($Session, $Game, $Compared, $Files, [double]$Now) {
    $diff = $Compared.Diff
    $notes = New-SwDict
    $ops = New-SwList
    if (-not [IO.Directory]::Exists($Game.Folder)) { return @{ Ops = $ops; Notes = $notes } }
    $local = $Compared.Scan.Found
    $owners = New-SwDict
    foreach ($rel in $local.Keys) {
        $key = (Get-SwTarget $rel).Key
        if (-not $owners.ContainsKey($key)) { $owners[$key] = New-SwList }
        $owners[$key].Add($rel)
    }
    $occupied = New-SwDict
    foreach ($rel in $Files.Keys) { $occupied[$Files[$rel]['key']] = $rel }
    $hasChildren = New-SwSet
    foreach ($key in $owners.Keys) {
        for ($i = $key.IndexOf($script:Nul); $i -ge 0; $i = $key.IndexOf($script:Nul, $i + 1)) {
            [void]$hasChildren.Add($key.Substring(0, $i))
        }
    }

    foreach ($rel in @($diff.Keys)) {
        $kind = $diff[$rel]
        if ($kind -cne 'local_changed' -and $kind -cne 'local_new' -and $kind -cne 'local_deleted') { continue }
        if ($Session.Held.Contains($rel)) { continue }
        $target = Get-SwTarget $rel
        $op = @{ op = $kind.Substring(6); file = $rel; path = $target.Path; class = $target.Class }
        if ($null -ne $target.Context) { $op['runContext'] = $target.Context }
        if ($kind -ceq 'local_deleted') {
            $special = $Files[$rel]['special']
            if ($special.Count -gt 0) {
                $notes[$rel] = 'not removed, because that would lose its ' + ($special -join ', ') + '. Remove it in Studio'
            }
            elseif ($Now - $Session.MissingSince[$rel] -ge $script:DeleteSettle) { $ops.Add(@{ Op = $op; After = $null }) }
            continue
        }
        if ($owners.ContainsKey($target.Key) -and $owners[$target.Key].Count -gt 1) {
            $notes[$rel] = 'two files are for the same script: ' + ($owners[$target.Key].ToArray() -join ' and ')
            continue
        }
        if ($kind -ceq 'local_new') {
            if ($occupied.ContainsKey($target.Key)) {
                $old = $occupied[$target.Key]
                if (-not $diff.ContainsKey($old) -or $diff[$old] -cne 'local_deleted') {
                    $notes[$rel] = "Studio already has another kind of script here ($old)"
                    continue
                }
            }
            # These two would come back from Studio under another file name.
            $leaf = $rel.Substring($rel.LastIndexOf('/') + 1)
            if ($leaf.StartsWith('init.', [StringComparison]::Ordinal) -and -not $hasChildren.Contains($target.Key)) {
                $notes[$rel] = 'this folder has only an init file. Use one normal file instead'
                continue
            }
            $flat = $null
            for ($i = $target.Key.IndexOf($script:Nul); $i -ge 0; $i = $target.Key.IndexOf($script:Nul, $i + 1)) {
                $above = $target.Key.Substring(0, $i)
                if (-not $owners.ContainsKey($above)) { continue }
                foreach ($o in $owners[$above]) {
                    if (-not $o.Substring($o.LastIndexOf('/') + 1).StartsWith('init.', [StringComparison]::Ordinal)) { $flat = $o }
                }
            }
            if ($null -ne $flat) {
                $notes[$rel] = "first move $flat into a folder as an init file"
                continue
            }
        }
        try {
            $full = Get-SwInside $Game.Folder $rel
            $modified = ([IO.File]::GetLastWriteTimeUtc($full) - [DateTime]'1970-01-01').TotalSeconds
            if ($Now - $modified -lt $script:SaveSettle) { continue }  # it may be half saved
            $bytes = [IO.File]::ReadAllBytes($full)
        }
        catch { continue }
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            $notes[$rel] = 'the file starts with a BOM. Save it as plain UTF-8'
            continue
        }
        try { $text = $script:Utf8Strict.GetString($bytes).Replace("`r`n", "`n") }
        catch {
            $notes[$rel] = 'the file is not UTF-8 text'
            continue
        }
        if ($text.Length -gt $script:MaxSource) {
            $notes[$rel] = 'too long for Studio'
            continue
        }
        $op['source'] = $text
        $ops.Add(@{ Op = $op; After = (Get-SwHash $bytes) })
    }

    # A script that replaces another, or goes inside its place, waits until the old one can go.
    $going = New-SwSet
    foreach ($o in $ops) { if ($o.Op.op -ceq 'deleted') { [void]$going.Add($o.Op.file) } }
    $waiting = New-SwSet
    foreach ($rel in @($diff.Keys)) {
        if ($diff[$rel] -ceq 'local_deleted' -and -not $going.Contains($rel)) { [void]$waiting.Add((Get-SwTarget $rel).Key) }
    }
    $ready = New-SwList
    foreach ($o in $ops) {
        $blocked = $false
        if ($o.Op.op -ceq 'new' -and $waiting.Count -gt 0) {
            $key = $null
            foreach ($part in $o.Op.path) {
                if ($null -eq $key) { $key = $part } else { $key = $key + $script:Nul + $part }
                if ($waiting.Contains($key)) { $blocked = $true }
            }
        }
        if ($blocked) {
            if (-not $notes.ContainsKey($o.Op.file)) { $notes[$o.Op.file] = 'waiting for the old script to be removed first' }
        }
        else { $ready.Add($o) }
    }

    # Removals first (inner before outer), then new scripts (outer before inner), then edits.
    $sorted = @($ready | Sort-Object -Property @(
            @{ Expression = { switch ($_.Op.op) { 'deleted' { 0 } 'new' { 1 } default { 2 } } } },
            @{ Expression = { if ($_.Op.op -ceq 'deleted') { - $_.Op.path.Length } else { $_.Op.path.Length } } }))
    $batch = New-SwList
    $size = 0
    foreach ($o in $sorted) {
        if ($o.Op.ContainsKey('source')) { $size += $script:Utf8.GetByteCount($o.Op.source) }
        if ($batch.Count -gt 0 -and $size -gt $script:PushBytes) { break }
        $batch.Add($o)
    }
    @{ Ops = $batch; Notes = $notes }
}

# ---------------------------------------------------------------- sessions
# A session runs from Start to Stop in one Studio window. Each place has its own.

function New-SwHub([string]$RootDir) {
    @{ Root = $RootDir; Sessions = (New-SwDict) }
}

function New-SwSession([string]$Client, [long]$PlaceId) {
    @{
        Token        = [Guid]::NewGuid().ToString('N')
        Client       = $Client
        PlaceId      = $PlaceId
        ActiveAt     = (Get-SwNow)
        Sources      = (New-SwDict)    # Studio path -> script text
        Files        = $null           # file -> script, from the last report
        Removed      = (New-SwDict)    # file -> when it left Studio
        Offered      = (New-SwDict)    # file -> what was just sent to Studio
        MissingSince = (New-SwDict)
        Held         = (New-SwSet)     # differences that wait for your choice
        Unsettled    = $null           # files that differed at Start and were never equal since
        Approved     = (New-SwDict)    # file -> Studio hash you chose to overwrite
        BackedUp     = (New-SwSet)
        Said         = (New-SwSet)
        Errors       = (New-SwDict)    # file -> why it could not be written
        Actions      = (New-SwList)
        Signature    = ''
        State        = $null
        LastSeen     = $null
        FirstCopy    = $false
    }
}

function Get-SwField($Message, [string]$Name, [type]$Type) {
    if (-not $Message.ContainsKey($Name)) { throw (New-SwError 'bad' "missing field: $Name") }
    $value = $Message[$Name]
    if ($Type -eq [array]) {
        if ($value -isnot [array]) { throw (New-SwError 'bad' "bad field: $Name") }
        return , $value
    }
    if ($value -isnot $Type) { throw (New-SwError 'bad' "bad field: $Name") }
    return $value
}

# A large PlaceId may be written as 1.2e+14, which reads as a fraction type.
function Get-SwPlaceId($Message) {
    if (-not $Message.ContainsKey('placeId')) { throw (New-SwError 'bad' 'missing field: placeId') }
    $value = $Message['placeId']
    if ($value -isnot [int] -and $value -isnot [long] -and $value -isnot [double] -and $value -isnot [decimal]) {
        throw (New-SwError 'bad' 'bad field: placeId')
    }
    $number = [double]$value
    if ([double]::IsNaN($number) -or $number -lt 0 -or $number -gt 9e15 -or [Math]::Floor($number) -ne $number) {
        throw (New-SwError 'bad' 'bad field: placeId')
    }
    return [long]$number
}

function Get-SwPath($Value) {
    if ($Value -isnot [array] -or $Value.Count -lt 2 -or $Value.Count -gt 64) { throw (New-SwError 'bad' 'bad script path') }
    foreach ($part in $Value) { if ($part -isnot [string] -or $part -eq '') { throw (New-SwError 'bad' 'bad script path') } }
    , [string[]]$Value
}

function Test-SwBusy($Session, [string]$Client) {
    ($null -ne $Session) -and ($Session.Client -cne $Client) -and ((Get-SwNow) - $Session.ActiveAt -le $script:StaleAfter)
}

function Get-SwSession($Hub, $Message) {
    $client = Get-SwField $Message 'client' ([string])
    $place = Get-SwPlaceId $Message
    $token = Get-SwField $Message 'token' ([string])
    $session = $null
    [void]$Hub.Sessions.TryGetValue([string]$place, [ref]$session)
    if ($null -eq $session -or $session.Token -cne $token -or $session.Client -cne $client) {
        if (Test-SwBusy $session $client) { throw (New-SwError 'busy' 'This game is open in another Studio window.') }
        throw (New-SwError 'ended' 'Syncing stopped. Press Start.')
    }
    $session
}

# The session's folder. If it is gone, the session ends; that is never read as removed files.
function Get-SwSessionGame($Hub, $Session) {
    $game = Find-SwGame $Hub.Root $Session.PlaceId
    if ($null -eq $game) {
        [void]$Hub.Sessions.Remove([string]$Session.PlaceId)
        throw (New-SwError 'folder_gone' 'The folder for this game is gone. Press Start to copy again.')
    }
    $game
}

function Invoke-SwHello($Hub, $Message) {
    $client = Get-SwField $Message 'client' ([string])
    $place = Get-SwPlaceId $Message
    $name = Get-SwField $Message 'placeName' ([string])
    $reply = @{ app = 'ScriptWatch'; protocol = $script:Protocol; version = $script:Version; folder = ''; exists = $false; busy = $false }
    if ($Message.ContainsKey('version') -and [string]$Message['version'] -cne $script:Version) {
        $reply['message'] = "The plugin is version $($Message['version']) and the program is version $($script:Version). Close the black window, run Start Script Watch again, then restart Studio."
        return $reply
    }
    if ($place -le 0) {
        $reply['message'] = 'Save your game to Roblox first.'
        return $reply
    }
    $game = Find-SwGame $Hub.Root $place
    if ($null -ne $game) {
        $reply['folder'] = 'Games\' + $game.Name
        $reply['exists'] = $true
    }
    else { $reply['folder'] = 'Games\' + (Get-SwNewFolderName $Hub.Root $name $place) }
    $session = $null
    [void]$Hub.Sessions.TryGetValue([string]$place, [ref]$session)
    $reply['busy'] = [bool](Test-SwBusy $session $client)
    $reply
}

function Invoke-SwStart($Hub, $Message) {
    $client = Get-SwField $Message 'client' ([string])
    $place = Get-SwPlaceId $Message
    $name = Get-SwField $Message 'placeName' ([string])
    if ((Get-SwField $Message 'version' ([string])) -cne $script:Version) {
        throw (New-SwError 'version' 'The plugin and the program are different versions.')
    }
    if ($place -le 0) { throw (New-SwError 'unsaved' 'Save your game to Roblox first.') }
    $old = $null
    [void]$Hub.Sessions.TryGetValue([string]$place, [ref]$old)
    if (Test-SwBusy $old $client) { throw (New-SwError 'busy' 'This game is open in another Studio window.') }
    if ($name.Length -gt 200) { $name = $name.Substring(0, 200) }
    $game = Find-SwGame $Hub.Root $place
    if ($null -eq $game) { $game = New-SwGameFolder $Hub.Root $place $name }
    $session = New-SwSession $client $place
    $Hub.Sessions[[string]$place] = $session
    Write-SwLog "Started: $($game.Name)"
    @{ token = $session.Token; folder = 'Games\' + $game.Name }
}

function Invoke-SwStop($Hub, $Message) {
    $session = Get-SwSession $Hub $Message
    [void]$Hub.Sessions.Remove([string]$session.PlaceId)
    Write-SwLog 'Stopped.'
    @{ ok = $true }
}

function Invoke-SwOpen($Hub, $Message) {
    $session = Get-SwSession $Hub $Message
    $game = Get-SwSessionGame $Hub $session
    # Only the folder of this place. Nothing from the network becomes part of the path.
    if ($script:OpenLog) { [IO.File]::AppendAllText($script:OpenLog, $game.Folder + "`n", $script:Utf8) }
    else { Invoke-Item -LiteralPath $game.Folder }
    @{ ok = $true }
}

function Invoke-SwSync($Hub, $Message) {
    $session = Get-SwSession $Hub $Message
    $session.ActiveAt = Get-SwNow
    if ($Message.ContainsKey('scripts')) {
        foreach ($s in (Get-SwField $Message 'scripts' ([array]))) {
            if ($s -isnot [Collections.IDictionary] -and $s -isnot [Collections.Generic.IDictionary[string, object]]) { throw (New-SwError 'bad' 'bad script') }
            $path = Get-SwPath $s['path']
            if ($s['source'] -isnot [string]) { throw (New-SwError 'bad' 'bad script text') }
            $session.Sources[[string]::Join($script:Nul, $path)] = $s['source']
        }
    }
    if (-not $Message.ContainsKey('manifest')) { return @{ ok = $true } }
    $entries = New-SwList
    foreach ($e in (Get-SwField $Message 'manifest' ([array]))) {
        if ($e -isnot [Collections.Generic.IDictionary[string, object]]) { throw (New-SwError 'bad' 'bad script entry') }
        $class = $e['class']
        if ($class -cne 'Script' -and $class -cne 'LocalScript' -and $class -cne 'ModuleScript') { throw (New-SwError 'bad' 'bad script class') }
        $context = $null
        if ($e.ContainsKey('runContext')) { $context = $e['runContext'] }
        if ($null -ne $context -and $context -isnot [string]) { throw (New-SwError 'bad' 'bad RunContext') }
        $special = @()
        if ($e.ContainsKey('special') -and $e['special'] -is [array]) {
            foreach ($x in $e['special']) { if ($x -isnot [string]) { throw (New-SwError 'bad' 'bad settings list') } }
            $special = $e['special']
        }
        $path = Get-SwPath $e['path']
        if (-not $session.Sources.ContainsKey([string]::Join($script:Nul, $path))) {
            $session.Sources.Clear()
            return @{ resend = $true }
        }
        $entries.Add(@{ path = $path; class = [string]$class; runContext = $context; special = [string[]]$special })
    }
    $game = Get-SwSessionGame $Hub $session
    $lock = Lock-SwFolder $game.Data
    try { return Update-SwGame $session $game $entries }
    finally { $lock.Dispose() }
}

# Takes one full report from Studio and decides what happens to each difference.
function Update-SwGame($Session, $Game, $Manifest) {
    $now = Get-SwNow
    $map = Get-SwMap $Manifest
    $files = $map.Files
    $old = $Session.Files
    foreach ($rel in @($files.Keys)) {
        $entry = $files[$rel]
        $source = $Session.Sources[$entry['key']]
        $before = $null
        if ($null -ne $old) { [void]$old.TryGetValue($rel, [ref]$before) }
        if ($null -ne $before -and [string]::Equals($before['source'], $source, [StringComparison]::Ordinal)) {
            $entry['hash'] = $before['hash']
            $entry['changedAt'] = $before['changedAt']
        }
        else {
            try { $entry['hash'] = Get-SwTextHash $source }
            catch {
                $map.Problems.Add([string]::Join('.', $entry['path']) + ': its text cannot be saved (bad characters)')
                [void]$map.BlockedRels.Add($rel)
                [void]$files.Remove($rel)
                continue
            }
            $entry['changedAt'] = $now
        }
        $entry['source'] = $source
        [void]$Session.Removed.Remove($rel)
    }
    if ($null -ne $old) {
        foreach ($rel in $old.Keys) { if (-not $files.ContainsKey($rel)) { $Session.Removed[$rel] = $now } }
    }
    $Session.Files = $files
    $state = @{ files = $files; blockedRels = @($map.BlockedRels); blockedPaths = @($map.BlockedPaths); problems = $map.Problems }
    $Session.State = $state
    $keep = New-SwDict
    foreach ($e in $Manifest) { $keep[$e['key']] = $Session.Sources[$e['key']] }
    $Session.Sources = $keep

    # state.json is only rewritten when something in it changed.
    $signature = New-Object Text.StringBuilder
    foreach ($rel in $files.Keys) { [void]$signature.Append($rel).Append($files[$rel]['hash']).Append(($files[$rel]['special'] -join ',')) }
    foreach ($p in $map.Problems) { [void]$signature.Append($p) }
    $signature = $signature.ToString()
    if ($signature -cne $Session.Signature -or -not [IO.File]::Exists($Game.Data + '\state.json')) {
        Write-SwJson ($Game.Data + '\state.json') $state
        $Session.Signature = $signature
    }

    # Text that was sent and has arrived is agreed on, even if the file has moved on since.
    $agreed = $null
    foreach ($rel in @($Session.Offered.Keys)) {
        $sent = $Session.Offered[$rel]
        $theirs = $null
        if ($files.ContainsKey($rel)) { $theirs = $files[$rel]['hash'] }
        if ($theirs -ceq $sent.After) {
            if ($null -eq $agreed) { $agreed = Read-SwBase $Game }
            if ($null -eq $sent.After) { [void]$agreed.Remove($rel) } else { $agreed[$rel] = $sent.After }
            $name = Get-SwScriptName $rel
            if ($sent.Kind -ceq 'new') { Add-SwAction $Session "Added $name to Studio" }
            elseif ($sent.Kind -ceq 'deleted') { Add-SwAction $Session "Removed $name from Studio" }
            else { Add-SwAction $Session "Updated $name in Studio" }
            [void]$Session.Offered.Remove($rel)
        }
    }

    if ($null -ne $agreed) { Write-SwJson ($Game.Data + '\base.json') $agreed }

    $first = $null -eq $Session.Unsettled
    if ($first) {
        $scan = Get-SwScan $Game
        # First copy: no script files at all, and nothing that could not be read.
        $Session.FirstCopy = ($scan.Found.Count -eq 0 -and $scan.Skipped.Count -eq 0 -and $scan.Problems.Count -eq 0)
        if ($Session.FirstCopy -and [IO.File]::Exists($Game.Data + '\base.json')) {
            # An emptied folder must not look like many removals.
            [IO.File]::Delete($Game.Data + '\base.json')
        }
        $Session.Unsettled = New-SwSet
    }
    $cmp = Compare-SwGame $Game $state
    Save-SwBase $Game $cmp.Base $cmp.OldBase
    $diff = $cmp.Diff
    if ($first -and -not $Session.FirstCopy) {
        foreach ($rel in $diff.Keys) { [void]$Session.Unsettled.Add($rel) }
        foreach ($rel in $cmp.Blocked) { [void]$Session.Unsettled.Add($rel) }
    }

    # What differed at Start waits for your choice, until both sides have been equal once.
    foreach ($rel in @($Session.Unsettled)) {
        if ($diff.ContainsKey($rel)) { [void]$Session.Held.Add($rel) }
        elseif (-not $cmp.Blocked.Contains($rel)) { [void]$Session.Unsettled.Remove($rel) }
    }
    foreach ($rel in @($Session.Held)) {
        if (-not $diff.ContainsKey($rel) -and -not $cmp.Blocked.Contains($rel)) { [void]$Session.Held.Remove($rel) }
    }
    foreach ($rel in @($Session.Approved.Keys)) { if (-not $diff.ContainsKey($rel)) { [void]$Session.Approved.Remove($rel) } }

    # Many removals at once look like a mistake, so you are asked. A removal of a script
    # with special settings is asked too, so the file can be brought back.
    foreach ($kind in 'studio_deleted', 'local_deleted') {
        $removals = New-SwList
        foreach ($rel in $diff.Keys) {
            if ($diff[$rel] -cne $kind) { continue }
            $hash = 'none'
            if ($files.ContainsKey($rel)) { $hash = $files[$rel]['hash'] }
            if ($Session.Approved.ContainsKey($rel) -and $Session.Approved[$rel] -ceq $hash) { continue }
            $removals.Add($rel)
        }
        foreach ($rel in $removals) {
            if ($removals.Count -gt $script:MaxDeletes -or ($kind -ceq 'local_deleted' -and $files[$rel]['special'].Count -gt 0)) {
                [void]$Session.Held.Add($rel)
            }
        }
    }

    # One script can be two files (when its kind changes). If one of them waits, both wait.
    $asked = New-SwSet
    foreach ($rel in $diff.Keys) {
        if ($Session.Held.Contains($rel) -or $diff[$rel] -ceq 'conflict') { [void]$asked.Add((Get-SwTarget $rel).Key) }
    }
    if ($asked.Count -gt 0) {
        foreach ($rel in $diff.Keys) { if ($asked.Contains((Get-SwTarget $rel).Key)) { [void]$Session.Held.Add($rel) } }
    }

    if (Update-SwFiles $Session $Game $cmp $now) {
        $cmp = Compare-SwGame $Game $state
        Save-SwBase $Game $cmp.Base $cmp.OldBase
        $diff = $cmp.Diff
    }

    $missing = New-SwDict
    foreach ($rel in $diff.Keys) {
        if ($diff[$rel] -ceq 'local_deleted') {
            $missing[$rel] = $now
            if ($Session.MissingSince.ContainsKey($rel)) { $missing[$rel] = $Session.MissingSince[$rel] }
        }
    }
    $Session.MissingSince = $missing
    $plan = Get-SwPushPlan $Session $Game $cmp $files $now
    $push = New-SwList
    $offered = New-SwDict
    foreach ($item in $plan.Ops) {
        $rel = $item.Op.file
        if ($files.ContainsKey($rel)) {
            if ($Session.BackedUp.Add($rel + $files[$rel]['hash'])) {
                try { Backup-SwCopy $Game 'studio' $rel ($script:Utf8Strict.GetBytes($files[$rel]['source'])) }
                catch {
                    [void]$Session.BackedUp.Remove($rel + $files[$rel]['hash'])
                    $Session.Errors[$rel] = "not sent, because the backup failed: $($_.Exception.Message)"
                    Write-SwOnce $Session "$rel : $($Session.Errors[$rel])"
                    continue
                }
            }
        }
        [void]$Session.Errors.Remove($rel)
        $offered[$rel] = @{ After = $item.After; Kind = $item.Op.op }
        $push.Add($item.Op)
    }
    $Session.Offered = $offered
    foreach ($rel in @($Session.Errors.Keys)) { if (-not $diff.ContainsKey($rel)) { [void]$Session.Errors.Remove($rel) } }

    $items = New-SwList
    foreach ($rel in $diff.Keys) {
        $target = Get-SwTarget $rel
        $studio = 'none'
        if ($files.ContainsKey($rel)) { $studio = $files[$rel]['hash'] }
        $mine = 'none'
        if ($cmp.FileHashes.ContainsKey($rel) -and $null -ne $cmp.FileHashes[$rel]) { $mine = $cmp.FileHashes[$rel] }
        $choice = $Session.Held.Contains($rel) -or $diff[$rel] -ceq 'conflict'
        $note = ''
        if ($Session.Errors.ContainsKey($rel)) { $note = $Session.Errors[$rel] }
        elseif ($plan.Notes.ContainsKey($rel)) { $note = $plan.Notes[$rel] }
        elseif ($choice -and $diff[$rel] -ceq 'local_deleted' -and $files[$rel]['special'].Count -gt 0) {
            $note = 'Studio has ' + ($files[$rel]['special'] -join ', ') + ' on it. To remove it, do that in Studio'
        }
        $label = $script:Labels[$diff[$rel]]
        # At Start nobody knows which side is newer, so the words take no side.
        if ($choice -and $Session.Unsettled.Contains($rel)) {
            if ($studio -ceq 'none') { $label = 'Only in your files' }
            elseif ($mine -ceq 'none') { $label = 'Only in Studio' }
            else { $label = 'Studio and your file are not the same' }
        }
        $saved = ''
        if ($choice -and $mine -cne 'none') { $saved = Get-SwSavedText $cmp.Scan.Found[$rel] }
        $items.Add(@{ file = $rel; group = [string]::Join('/', $target.Path); state = $diff[$rel]
                label = $label; saved = $saved; choice = $choice; studio = $studio; local = $mine; note = $note })
    }
    $problems = New-SwList
    foreach ($p in $map.Problems) { $problems.Add($p) }
    foreach ($p in $cmp.Problems) { $problems.Add($p) }
    foreach ($p in $problems) { Write-SwOnce $Session "Skipped: $p" }
    if ($problems.Count -gt 100) { $problems.RemoveRange(100, $problems.Count - 100) }

    $held = New-SwList
    foreach ($item in $items) { if ($item.choice) { $held.Add($item.file) } }
    Write-SwJson ($Game.Data + '\seen.json') @{ lastSeen = $now; needsChoice = $held }
    $Session.LastSeen = $now
    $Session.ActiveAt = Get-SwNow
    @{ push = $push; diff = $items; problems = $problems; count = $files.Count; actions = $Session.Actions }
}

# Copies into the files what changed only in Studio. True if anything was copied.
function Update-SwFiles($Session, $Game, $Compared, [double]$Now) {
    $done = New-SwList
    $files = $Session.Files
    foreach ($rel in @($Compared.Diff.Keys)) {
        $kind = $Compared.Diff[$rel]
        if ($kind -cne 'studio_changed' -and $kind -cne 'studio_new' -and $kind -cne 'studio_deleted') { continue }
        if ($Session.Held.Contains($rel)) { continue }
        $entry = $null
        $changed = $Now
        if ($files.ContainsKey($rel)) {
            $entry = $files[$rel]
            $changed = $entry['changedAt']
        }
        elseif ($Session.Removed.ContainsKey($rel)) { $changed = $Session.Removed[$rel] }
        # The very first copy overwrites nothing, so it does not wait.
        if (-not $Session.FirstCopy -and $Now - $changed -lt $script:Settle) { continue }
        try {
            $was = $null
            if ($Compared.Base.ContainsKey($rel)) { $was = $Compared.Base[$rel] }
            if ((Get-SwFileHash (Get-SwInside $Game.Folder $rel)) -cne $was) { continue }  # saved a moment ago
            Set-SwFromStudio $Game $rel $entry $Compared.Base
        }
        catch {
            $Session.Errors[$rel] = "could not write the file: $($_.Exception.Message)"
            Write-SwOnce $Session "$rel : $($Session.Errors[$rel])"
            continue
        }
        [void]$Session.Errors.Remove($rel)
        $name = Get-SwScriptName $rel
        if ($null -ne $entry) { $done.Add("Saved $name to file") }
        else { $done.Add("Removed the file of $name") }
    }
    $Session.FirstCopy = $false
    if ($done.Count -eq 0) { return $false }
    Write-SwJson ($Game.Data + '\base.json') $Compared.Base
    if ($done.Count -gt 6) { Add-SwAction $Session "Copied $($done.Count) scripts from Studio to files" }
    else { foreach ($text in $done) { Add-SwAction $Session $text } }
    return $true
}

# "Keep Studio" or "Keep file". Each script is checked against what the person saw.
function Invoke-SwChoose($Hub, $Message) {
    $session = Get-SwSession $Hub $Message
    $keep = Get-SwField $Message 'keep' ([string])
    if ($keep -cne 'studio' -and $keep -cne 'file') { throw (New-SwError 'bad' 'bad choice') }
    $game = Get-SwSessionGame $Hub $session
    if ($null -eq $session.State) { throw (New-SwError 'ended' 'No report yet. Try again.') }

    # One script may be two files (when its kind changes), so choices are made per script.
    $groups = New-Object 'Collections.Generic.SortedDictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($item in (Get-SwField $Message 'items' ([array]))) {
        if ($item -isnot [Collections.Generic.IDictionary[string, object]] -or $item['file'] -isnot [string] -or
            $item['studio'] -isnot [string] -or $item['local'] -isnot [string]) { throw (New-SwError 'bad' 'bad item') }
        $target = Get-SwTarget $item['file']
        if ($null -eq $target) { throw (New-SwError 'bad' 'bad file') }
        if (-not $groups.ContainsKey($target.Key)) { $groups[$target.Key] = New-SwList }
        $groups[$target.Key].Add($item)
    }

    $results = New-SwList
    $done = New-SwList
    $lock = Lock-SwFolder $game.Data
    try {
        $cmp = Compare-SwGame $game $session.State
        $files = $session.State['files']
        $byScript = New-SwDict
        foreach ($rel in $cmp.Diff.Keys) {
            $key = (Get-SwTarget $rel).Key
            if (-not $byScript.ContainsKey($key)) { $byScript[$key] = New-SwList }
            $byScript[$key].Add($rel)
        }
        $base = Read-SwBase $game
        $changed = $false
        try {
            foreach ($key in $groups.Keys) {
                $items = $groups[$key]
                $why = $null
                $listed = New-SwSet
                foreach ($item in $items) {
                    $rel = $item['file']
                    [void]$listed.Add($rel)
                    $studio = 'none'
                    if ($files.ContainsKey($rel)) { $studio = $files[$rel]['hash'] }
                    $mine = 'none'
                    if ($cmp.FileHashes.ContainsKey($rel) -and $null -ne $cmp.FileHashes[$rel]) { $mine = $cmp.FileHashes[$rel] }
                    if (-not $cmp.Diff.ContainsKey($rel) -or -not ($session.Held.Contains($rel) -or $cmp.Diff[$rel] -ceq 'conflict') -or
                        $studio -cne $item['studio'] -or $mine -cne $item['local']) {
                        $why = 'It changed just now. Look again.'
                    }
                    elseif ($keep -ceq 'file' -and $mine -ceq 'none' -and $files.ContainsKey($rel) -and $files[$rel]['special'].Count -gt 0) {
                        $why = 'Studio has ' + ($files[$rel]['special'] -join ', ') + ' on it. Remove it in Studio.'
                    }
                }
                if ($byScript.ContainsKey($key)) {
                    foreach ($rel in $byScript[$key]) { if (-not $listed.Contains($rel)) { $why = 'It changed just now. Look again.' } }
                }
                if ($null -eq $why) {
                    try {
                        foreach ($item in $items) {
                            $rel = $item['file']
                            $entry = $null
                            if ($files.ContainsKey($rel)) { $entry = $files[$rel] }
                            $name = Get-SwScriptName $rel
                            if ($keep -ceq 'studio') {
                                # Look at the file once more, right before it is replaced.
                                $mine = Get-SwFileHash (Get-SwInside $game.Folder $rel)
                                if ($null -eq $mine) { $mine = 'none' }
                                if ($mine -cne $item['local']) { throw (New-SwError 'changed' 'It changed just now. Look again.') }
                                Set-SwFromStudio $game $rel $entry $base
                                if ($null -ne $entry) { $done.Add("Saved $name to file") }
                                else { $done.Add("Removed the file of $name") }
                            }
                            elseif ($null -ne $entry) {
                                Backup-SwCopy $game 'studio' $rel ($script:Utf8Strict.GetBytes($entry['source']))
                                $base[$rel] = $entry['hash']
                                $session.Approved[$rel] = $entry['hash']
                            }
                            else {
                                [void]$base.Remove($rel)
                                $session.Approved[$rel] = 'none'
                            }
                            $changed = $true
                            [void]$session.Held.Remove($rel)
                            [void]$session.Unsettled.Remove($rel)
                        }
                    }
                    catch { $why = $_.Exception.Message }
                }
                $ok = $null -eq $why
                if ($ok) { $why = '' }
                $results.Add(@{ group = $key.Replace($script:Nul, '/'); ok = $ok; message = $why })
            }
        }
        finally {
            if ($changed) { Write-SwJson ($game.Data + '\base.json') $base }
        }
    }
    finally { $lock.Dispose() }
    if ($done.Count -gt 6) { Add-SwAction $session "Copied $($done.Count) scripts from Studio to files" }
    else { foreach ($text in $done) { Add-SwAction $session $text } }
    @{ results = $results }
}

# One request. Returns the reply; a plain "no" comes back as @{ error; message }.
function Invoke-SwAction($Hub, [string]$Action, $Message) {
    try {
        switch -CaseSensitive ($Action) {
            'ping' { return @{ app = 'ScriptWatch'; version = $script:Version } }
            'hello' { return Invoke-SwHello $Hub $Message }
            'start' { return Invoke-SwStart $Hub $Message }
            'stop' { return Invoke-SwStop $Hub $Message }
            'sync' { return Invoke-SwSync $Hub $Message }
            'choose' { return Invoke-SwChoose $Hub $Message }
            'open' { return Invoke-SwOpen $Hub $Message }
        }
    }
    catch {
        $code = $_.Exception.Data['code']
        if ($null -eq $code -or $code -ceq 'bad') { throw }
        return @{ error = $code; message = $_.Exception.Message }
    }
}

# ---------------------------------------------------------------- network
# A small HTTP server on a TcpListener. HttpListener was not used: its "localhost" address
# listens on every network card and only filters by name, and "127.0.0.1" needs admin setup.

$script:Routes = New-SwSet
foreach ($r in 'ping', 'hello', 'start', 'stop', 'sync', 'choose', 'open') { [void]$script:Routes.Add("/sw/v2/$r") }

function New-SwListener([int]$ListenPort) {
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $ListenPort)
    $listener.ExclusiveAddressUse = $true
    $listener.Start()
    , $listener
}

function Send-SwResponse($Connection, [int]$Code, [string]$Body) {
    $reasons = @{ 200 = 'OK'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 411 = 'Length Required'
        413 = 'Payload Too Large'; 500 = 'Server Error'; 501 = 'Not Implemented' }
    $bytes = $script:Utf8.GetBytes($Body)
    $head = "HTTP/1.1 $Code $($reasons[$Code])`r`nContent-Type: application/json`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n"
    $headBytes = $script:Latin1.GetBytes($head)
    try {
        $socket = $Connection.Socket
        $socket.Blocking = $true
        $socket.SendTimeout = 5000
        [void]$socket.Send($headBytes)
        if ($bytes.Length -gt 0) { [void]$socket.Send($bytes) }
        $socket.Shutdown([Net.Sockets.SocketShutdown]::Send)
        # Read what is left, so Windows does not cut the reply off.
        $rest = New-Object byte[] 65536
        for ($i = 0; $i -lt 64 -and $socket.Available -gt 0; $i++) { [void]$socket.Receive($rest) }
    }
    catch { }
}

# Looks at what has arrived. Returns $true when the connection is finished.
function Step-SwConnection($Hub, $Connection, [int]$ListenPort) {
    $buffer = $Connection.Buffer
    if ($Connection.BodyStart -lt 0) {
        $length = [int][Math]::Min($buffer.Length, 16384)
        $text = $script:Latin1.GetString($buffer.GetBuffer(), 0, $length)
        $end = $text.IndexOf("`r`n`r`n", [StringComparison]::Ordinal)
        if ($end -lt 0) { return ($buffer.Length -ge 16384) }
        $lines = $text.Substring(0, $end).Split([string[]]@("`r`n"), [StringSplitOptions]::None)
        $request = $lines[0].Split(' ')
        if ($request.Length -ne 3) { Send-SwResponse $Connection 400 ''; return $true }
        $headers = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
        for ($i = 1; $i -lt $lines.Length; $i++) {
            $colon = $lines[$i].IndexOf(':')
            if ($colon -le 0) { Send-SwResponse $Connection 400 ''; return $true }
            $name = $lines[$i].Substring(0, $colon)
            # A repeat of one of the headers that are checked is refused.
            if ($headers.ContainsKey($name) -and @('Host', 'Content-Length', 'Transfer-Encoding', 'Origin', 'X-Script-Watch') -contains $name) {
                Send-SwResponse $Connection 400 ''
                return $true
            }
            $headers[$name] = $lines[$i].Substring($colon + 1).Trim()
        }
        $code = 0
        $hostName = ''
        if ($headers.ContainsKey('Host')) { $hostName = $headers['Host'].ToLowerInvariant() }
        $size = ''
        if ($headers.ContainsKey('Content-Length')) { $size = $headers['Content-Length'] }
        if ($request[0] -cne 'POST') { $code = 501 }
        # Host: stops a web page from reaching us through a web name it controls.
        elseif ($hostName -cne "localhost:$ListenPort" -and $hostName -cne "127.0.0.1:$ListenPort") { $code = 403 }
        # A web page cannot send this header to another site without asking first, and we never agree.
        elseif (-not $headers.ContainsKey('X-Script-Watch') -or $headers['X-Script-Watch'] -cne '1' -or $headers.ContainsKey('Origin')) { $code = 403 }
        elseif ($headers.ContainsKey('Transfer-Encoding') -or $size -cnotmatch '^[0-9]{1,12}$') { $code = 411 }
        elseif ([long]$size -gt $script:MaxBody) { $code = 413 }
        elseif (-not $script:Routes.Contains($request[1])) { $code = 404 }
        if ($code -ne 0) { Send-SwResponse $Connection $code ''; return $true }
        $Connection.BodyStart = $end + 4
        $Connection.BodyLength = [int]$size
        $Connection.Action = $request[1].Substring($request[1].LastIndexOf('/') + 1)
        if ($headers.ContainsKey('Expect') -and $buffer.Length -lt $Connection.BodyStart + $Connection.BodyLength) {
            try { [void]$Connection.Socket.Send($script:Latin1.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")) } catch { }
        }
    }
    if ($buffer.Length -lt $Connection.BodyStart + $Connection.BodyLength) { return $false }
    $code = 200
    $reply = ''
    $message = $null
    try {
        $text = $script:Utf8Strict.GetString($buffer.GetBuffer(), $Connection.BodyStart, $Connection.BodyLength)
        $message = ConvertFrom-SwJson $text
    }
    catch { $code = 400 }
    if ($code -eq 200 -and $message -isnot [Collections.Generic.IDictionary[string, object]]) { $code = 400 }
    if ($code -eq 200) {
        try { $reply = ConvertTo-SwJson (Invoke-SwAction $Hub $Connection.Action $message) }
        catch {
            if ($_.Exception.Data['code'] -ceq 'bad') { $code = 400 }
            else {
                $code = 500
                Write-SwLog "Error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
            }
        }
    }
    Send-SwResponse $Connection $code $reply
    return $true
}

function Start-SwServer($Hub, $Listener) {
    $listenPort = ([Net.IPEndPoint]$Listener.LocalEndpoint).Port
    $connections = New-SwList
    $chunk = New-Object byte[] 65536
    try {
        while ($true) {
            $waiting = New-Object Collections.ArrayList
            [void]$waiting.Add($Listener.Server)
            foreach ($c in $connections) { [void]$waiting.Add($c.Socket) }
            [Net.Sockets.Socket]::Select($waiting, $null, $null, 250000)
            if ($Listener.Pending() -and $connections.Count -lt 32) {
                $socket = $Listener.AcceptSocket()
                $socket.Blocking = $false
                $connections.Add(@{ Socket = $socket; Buffer = (New-Object IO.MemoryStream); BodyStart = -1
                        BodyLength = 0; Action = ''; Since = [DateTime]::UtcNow })
            }
            for ($i = $connections.Count - 1; $i -ge 0; $i--) {
                $c = $connections[$i]
                $done = $false
                try {
                    if ($c.Socket.Poll(0, [Net.Sockets.SelectMode]::SelectRead)) {
                        $got = 0
                        while ($c.Socket.Available -gt 0 -and $c.Buffer.Length -le $script:MaxBody + 16384) {
                            $n = $c.Socket.Receive($chunk)
                            $c.Buffer.Write($chunk, 0, $n)
                            $got += $n
                        }
                        if ($got -eq 0) { $done = $true }  # the other side closed it
                        else { $done = Step-SwConnection $Hub $c $listenPort }
                    }
                    # An idle connection is dropped. It never holds up the others.
                    if (-not $done -and ([DateTime]::UtcNow - $c.Since).TotalSeconds -gt 15) { $done = $true }
                }
                catch { $done = $true }
                if ($done) {
                    $c.Socket.Close()
                    $connections.RemoveAt($i)
                }
            }
            foreach ($session in @($Hub.Sessions.Values)) {
                if ($null -ne $session.LastSeen -and (Get-SwNow) - $session.LastSeen -gt $script:StaleAfter) {
                    $session.LastSeen = $null
                    Write-SwLog "No news from Studio for $($script:StaleAfter) seconds. (Closed, in Play mode, or stopped.)"
                }
            }
        }
    }
    finally {
        foreach ($c in $connections) { $c.Socket.Close() }
        $Listener.Stop()
    }
}

# Is the program on this port Script Watch?
function Test-SwRunning([int]$ListenPort) {
    $client = New-Object Net.Sockets.TcpClient
    try {
        if (-not $client.ConnectAsync([Net.IPAddress]::Loopback, $ListenPort).Wait(2000)) { return $false }
        $client.ReceiveTimeout = 3000
        $stream = $client.GetStream()
        $request = $script:Latin1.GetBytes("POST /sw/v2/ping HTTP/1.1`r`nHost: localhost:$ListenPort`r`nX-Script-Watch: 1`r`nContent-Length: 2`r`nConnection: close`r`n`r`n{}")
        $stream.Write($request, 0, $request.Length)
        $reader = New-Object IO.StreamReader($stream, $script:Utf8)
        return $reader.ReadToEnd().Contains('"ScriptWatch"')
    }
    catch { return $false }
    finally { $client.Close() }
}

# ---------------------------------------------------------------- the plugin

# Copies the plugin into Studio's plugin folder. Returns 'added', 'updated', 'same' or 'foreign'.
function Install-SwPlugin([string]$Source, [string]$PluginsDir) {
    [void][IO.Directory]::CreateDirectory($PluginsDir)
    $target = $PluginsDir + '\ScriptWatch.lua'
    $new = [IO.File]::ReadAllBytes($Source)
    $result = 'added'
    if ([IO.File]::Exists($target)) {
        $old = [IO.File]::ReadAllBytes($target)
        if ((Get-SwHash $old) -ceq (Get-SwHash $new)) { return 'same' }
        # Only a file that is clearly ours is replaced.
        if (-not $script:Utf8.GetString($old).TrimStart([char]0xFEFF).StartsWith('-- Script Watch', [StringComparison]::Ordinal)) {
            return 'foreign'
        }
        $result = 'updated'
    }
    Write-SwBytes $target $new
    return $result
}

# ---------------------------------------------------------------- commands

function Get-SwPort([string]$RootDir) {
    if ($Port -gt 0) { return $Port }
    $file = $RootDir + '\port.txt'
    if ([IO.File]::Exists($file)) {
        $number = 0
        if (-not [int]::TryParse([IO.File]::ReadAllText($file).Trim(), [ref]$number) -or $number -lt 1024 -or $number -gt 65535) {
            throw (New-SwError 'port' 'port.txt must hold one number from 1024 to 65535.')
        }
        return $number
    }
    return $script:DefaultPort
}

function Invoke-SwStartCommand([string]$RootDir) {
    Write-Host ''
    Write-Host "Script Watch for Roblox Studio: edit your Roblox game's scripts as files on your PC"
    Write-Host "Version $($script:Version). Not made by or affiliated with Roblox."
    Write-Host ''
    if ($LauncherVersion -and $LauncherVersion -cne $script:Version) {
        Write-Host "The files here are from different versions ($LauncherVersion and $($script:Version))."
        Write-Host 'Extract the zip again into a new folder.'
        return 2
    }
    $listenPort = Get-SwPort $RootDir
    if (Test-SwRunning $listenPort) {
        Write-Host 'Script Watch is already running. Use that window. You can close this one.'
        return 0
    }
    try { $listener = New-SwListener $listenPort }
    catch {
        Write-Host "Another program is using port $listenPort, so Script Watch cannot start."
        Write-Host 'Close that program, or see "Change the port" in the instructions.'
        return 2
    }
    try {
        # The folder must be writable.
        [void][IO.Directory]::CreateDirectory($RootDir + '\Games')
        if (-not $env:LOCALAPPDATA) { throw (New-SwError 'env' 'Windows did not say where your AppData folder is.') }
        $plugins = $env:LOCALAPPDATA + '\Roblox\Plugins'
        $source = $PSScriptRoot + '\ScriptWatch.lua'
        try { $installed = Install-SwPlugin $source $plugins }
        catch {
            $installed = 'failed'
            Write-Host "Could not add the plugin: $($_.Exception.Message)"
            Write-Host "Copy app\ScriptWatch.lua into $plugins yourself."
        }
        if ($installed -ceq 'added') { Write-Host "Added the Studio plugin to $plugins" }
        elseif ($installed -ceq 'updated') { Write-Host "Updated the Studio plugin in $plugins" }
        elseif ($installed -ceq 'foreign') {
            Write-Host "$plugins\ScriptWatch.lua is another program's file. It was not replaced."
        }
        if (($installed -ceq 'added' -or $installed -ceq 'updated') -and (Get-Process -Name 'RobloxStudioBeta' -ErrorAction SilentlyContinue)) {
            Write-Host ''
            Write-Host 'Roblox Studio is open. Close it and open it again, so it loads the plugin.'
        }
        Write-Host ''
        Write-Host 'Running. Keep this window open while you work.'
        Write-Host ''
        Write-Host '  1. Open your game in Roblox Studio.'
        Write-Host '  2. On the Plugins tab, click Script Watch.'
        Write-Host '  3. Press Start.'
        Write-Host ''
        Write-Host "Your files will be in: $RootDir\Games"
        Write-Host ''
        Start-SwServer (New-SwHub $RootDir) $listener
    }
    finally { $listener.Stop() }
    return 0
}

# Reads only. Writes nothing.
function Get-SwStatus([string]$RootDir) {
    $all = Get-SwGames $RootDir
    $games = New-SwList
    foreach ($game in $all.Games) {
        $info = @{ folder = $game.Folder; placeId = $game.PlaceId; name = $game.Name; studioConnected = $false
            secondsSinceReport = $null; differences = $null; needsChoice = $null; skipped = $null }
        $seen = Read-SwJson ($game.Data + '\seen.json')
        $state = Read-SwJson ($game.Data + '\state.json')
        if ($null -ne $seen) {
            $age = [Math]::Round((Get-SwNow) - [double]$seen['lastSeen'])
            $info.secondsSinceReport = $age
            $info.studioConnected = ($age -le $script:StaleAfter) -and ($null -ne $state)
        }
        if ($info.studioConnected) {
            $cmp = Compare-SwGame $game $state
            $differences = New-SwList
            foreach ($rel in $cmp.Diff.Keys) { $differences.Add(@{ file = $rel; state = $cmp.Diff[$rel] }) }
            $skipped = New-SwList
            foreach ($p in $state['problems']) { $skipped.Add($p) }
            foreach ($p in $cmp.Problems) { $skipped.Add($p) }
            $info.differences = $differences
            $info.needsChoice = @($seen['needsChoice'])
            $info.skipped = $skipped
        }
        $games.Add($info)
    }
    @{ version = $script:Version; games = $games; damagedFolders = $all.Damaged }
}

function Invoke-SwStatusCommand([string]$RootDir) {
    $status = Get-SwStatus $RootDir
    $code = 0
    $live = 0
    foreach ($g in $status.games) {
        if ($g.studioConnected) {
            $live++
            if ($g.differences.Count -gt 0) { $code = 1 }
        }
    }
    if ($live -eq 0) { $code = 2 }
    if ($Json) {
        Write-Host (ConvertTo-SwJson $status)
        return $code
    }
    if ($status.games.Count -eq 0) { Write-Host 'No games yet.' }
    foreach ($g in $status.games) {
        Write-Host "$($g.name)  (PlaceId $($g.placeId))"
        if (-not $g.studioConnected) {
            Write-Host '  Unknown: Studio is not reporting. Do not assume that nothing changed.'
            continue
        }
        if ($g.differences.Count -eq 0) { Write-Host '  No differences.' }
        foreach ($d in $g.differences) {
            $ask = ''
            if ($g.needsChoice -ccontains $d.file) { $ask = '  [needs your choice]' }
            Write-Host "  $($d.state.PadRight(15)) $($d.file)$ask"
        }
        foreach ($p in $g.skipped) { Write-Host "  Skipped: $p" }
    }
    foreach ($name in $status.damagedFolders) { Write-Host "Damaged folder in Games: $name" }
    return $code
}

function Invoke-SwMain {
    if ($Root) { $rootDir = [IO.Path]::GetFullPath($Root) }
    else { $rootDir = [IO.Path]::GetDirectoryName($PSScriptRoot) }
    $rootDir = $rootDir.TrimEnd('\')
    if ([Console]::IsOutputRedirected) { try { [Console]::OutputEncoding = $script:Utf8 } catch { } }
    try {
        switch ($Command) {
            'start' { return Invoke-SwStartCommand $rootDir }
            'status' { return Invoke-SwStatusCommand $rootDir }
            'version' { Write-Host "Script Watch $($script:Version)"; return 0 }
            default {
                Write-Host 'Commands: start, status [-Json], version'
                return 2
            }
        }
    }
    catch {
        Write-Host "Error: $($_.Exception.Message)"
        return 2
    }
}

# The tests load the functions with ". .\ScriptWatch.ps1" without starting anything.
if ($MyInvocation.InvocationName -ne '.') { exit (Invoke-SwMain) }
