# Tests for Script Watch. No extra tools needed:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-ScriptWatch.ps1
# Everything happens in temporary folders. Nothing is added to Studio and no window is opened.
# This file must stay ASCII only.
param([string]$Only = '')

$Source = [IO.Path]::GetDirectoryName($PSScriptRoot)
$Helper = "$Source\app\ScriptWatch.ps1"
. $Helper
# Keep the output to the test results.
function Write-SwLog([string]$Text) { }

$script:Passed = 0
$script:Failed = 0
$script:Temp = [IO.Path]::GetTempPath().TrimEnd('\') + '\swtest-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
[void][IO.Directory]::CreateDirectory($script:Temp)
$script:Links = New-Object Collections.ArrayList
$script:Processes = New-Object Collections.ArrayList

$Thai = -join [char[]](0x0E23, 0x0E30, 0x0E1A, 0x0E1A)
$ThaiText = '-- ' + (-join [char[]](0x0E2A, 0x0E27, 0x0E31, 0x0E2A, 0x0E14, 0x0E35)) + "`nreturn 1`n"
$RS = 'ReplicatedStorage'

# ---------------------------------------------------------------- a fake plugin

$script:ServerPort = 0
function Send-Raw([int]$ToPort, [string]$Head, [byte[]]$Body) {
    $client = New-Object Net.Sockets.TcpClient
    $client.Connect([Net.IPAddress]::Loopback, $ToPort)
    $client.ReceiveTimeout = 15000
    $stream = $client.GetStream()
    $bytes = [Text.Encoding]::ASCII.GetBytes($Head + "`r`n`r`n")
    $stream.Write($bytes, 0, $bytes.Length)
    if ($Body.Length -gt 0) { $stream.Write($Body, 0, $Body.Length) }
    $reader = New-Object IO.StreamReader($stream, (New-Object Text.UTF8Encoding($false)))
    $text = $reader.ReadToEnd()
    $client.Close()
    $status = 0
    if ($text -match '^HTTP/1\.1 (\d+)') { $status = [int]$Matches[1] }
    $at = $text.IndexOf("`r`n`r`n")
    @{ Status = $status; Body = $text.Substring($at + 4) }
}

function Send-Request([string]$Action, $Body) {
    $json = ConvertTo-SwJson $Body
    if ($script:ServerPort -eq 0) {
        # Only what survives the network reaches the engine and comes back.
        $reply = Invoke-SwAction $script:Hub $Action (ConvertFrom-SwJson $json)
        return , (ConvertFrom-SwJson (ConvertTo-SwJson $reply))
    }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
    $head = "POST /sw/v2/$Action HTTP/1.1`r`nHost: localhost:$($script:ServerPort)`r`nX-Script-Watch: 1`r`nContent-Length: $($bytes.Length)"
    $response = Send-Raw $script:ServerPort $head $bytes
    if ($response.Status -ne 200) { throw "HTTP $($response.Status) for $Action" }
    , (ConvertFrom-SwJson $response.Body)
}

function New-Studio([long]$Place = 111, [string]$Client = 'window-a', [string]$Name = 'My Game') {
    @{ Place = $Place; Client = $Client; Name = $Name; Token = ''; Scripts = (New-Object Collections.ArrayList); Last = $null }
}

function Add-Script($Studio, [string]$Path, [string]$Text, [string]$Class = 'ModuleScript', $Context = $null, $Special = @()) {
    $s = @{ path = [string[]]$Path.Split('.'); class = $Class; context = $Context; special = [string[]]$Special; source = $Text; sent = $null }
    [void]$Studio.Scripts.Add($s)
    $s
}

function Get-Script($Studio, [string]$Path) {
    foreach ($s in $Studio.Scripts) { if (($s.path -join '.') -ceq $Path) { return $s } }
    return $null
}

function Start-Studio($Studio) {
    $reply = Send-Request 'start' @{ client = $Studio.Client; placeId = $Studio.Place; placeName = $Studio.Name; version = '1.1.1' }
    if ($reply.ContainsKey('token')) {
        $Studio.Token = $reply['token']
        foreach ($s in $Studio.Scripts) { $s.sent = $null }
    }
    , $reply
}

function New-Body($Studio) { @{ client = $Studio.Client; placeId = $Studio.Place; token = $Studio.Token } }

function Sync-Studio($Studio) {
    $counts = New-Object 'Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
    $changed = New-Object 'Collections.Generic.List[object]'
    $manifest = New-Object 'Collections.Generic.List[object]'
    foreach ($s in $Studio.Scripts) {
        $key = $s.path -join '.'
        if ($counts.ContainsKey($key)) { $counts[$key]++ } else { $counts[$key] = 1 }
        $entry = @{ path = $s.path; class = $s.class; special = $s.special }
        if ($null -ne $s.context) { $entry.runContext = $s.context }
        $manifest.Add($entry)
        $stamp = $key + [char]0 + $s.source
        if ($s.sent -cne $stamp) {
            $changed.Add(@{ path = $s.path; source = $s.source })
            $s.sent = $stamp
        }
    }
    $body = New-Body $Studio
    $body.scripts = $changed
    $reply = Send-Request 'sync' $body
    if ($reply.ContainsKey('error')) { return , $reply }
    foreach ($s in $Studio.Scripts) { if ($counts[($s.path -join '.')] -gt 1) { $s.sent = $null } }
    $body = New-Body $Studio
    $body.manifest = $manifest
    $reply = Send-Request 'sync' $body
    if ($reply.ContainsKey('resend')) {
        foreach ($s in $Studio.Scripts) { $s.sent = $null }
        return , (Sync-Studio $Studio)
    }
    if ($reply.ContainsKey('push')) {
        foreach ($op in $reply['push']) {
            $path = $op['path'] -join '.'
            if ($op['op'] -ceq 'deleted') { $Studio.Scripts.Remove((Get-Script $Studio $path)) }
            elseif ($op['op'] -ceq 'new') {
                $context = $null
                if ($op.ContainsKey('runContext')) { $context = $op['runContext'] }
                [void](Add-Script $Studio $path $op['source'] $op['class'] $context)
            }
            else { (Get-Script $Studio $path).source = $op['source'] }
        }
    }
    $Studio.Last = $reply
    , $reply
}

function Wait-Later([double]$Seconds = 20) { $script:ClockOffset += $Seconds }

# Two reports far enough apart for both directions to act.
function Settle-Studio($Studio) {
    [void](Sync-Studio $Studio)
    Wait-Later
    , (Sync-Studio $Studio)
}

function Connect-Studio($Studio) {
    $reply = Start-Studio $Studio
    Assert-True ($reply.ContainsKey('token')) "start failed: $(ConvertTo-SwJson $reply)"
}

function Get-Choices($Reply) {
    $list = New-Object 'Collections.Generic.List[object]'
    foreach ($d in $Reply['diff']) { if ($d['choice']) { $list.Add(@{ file = $d['file']; studio = $d['studio']; local = $d['local'] }) } }
    , $list
}

function Choose-Studio($Studio, [string]$Keep, $Items) {
    $body = New-Body $Studio
    $body.keep = $Keep
    $body.items = $Items
    , (Send-Request 'choose' $body)
}

# ---------------------------------------------------------------- helpers

function Get-Folder([string]$Name = 'My Game') { "$($script:Root)\Games\$Name" }
function Put([string]$Rel, [string]$Text, [string]$Game = 'My Game') {
    $path = (Get-Folder $Game) + '\' + $Rel.Replace('/', '\')
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllBytes($path, (New-Object Text.UTF8Encoding($false)).GetBytes($Text))
}
function Get([string]$Rel, [string]$Game = 'My Game') {
    $path = (Get-Folder $Game) + '\' + $Rel.Replace('/', '\')
    if (-not [IO.File]::Exists($path)) { return $null }
    (New-Object Text.UTF8Encoding($false)).GetString([IO.File]::ReadAllBytes($path))
}
function Drop([string]$Rel, [string]$Game = 'My Game') { [IO.File]::Delete((Get-Folder $Game) + '\' + $Rel.Replace('/', '\')) }
function Get-Scripts-On-Disk([string]$Game = 'My Game') {
    $folder = Get-Folder $Game
    if (-not [IO.Directory]::Exists($folder)) { return , @() }
    , @([IO.Directory]::GetFiles($folder, '*.luau', 'AllDirectories') | Where-Object { $_ -notlike '*.script-watch*' } |
            ForEach-Object { $_.Substring($folder.Length + 1).Replace('\', '/') } | Sort-Object)
}
function Get-Backups([string]$Game = 'My Game') {
    $folder = (Get-Folder $Game) + '\.script-watch\backup'
    if (-not [IO.Directory]::Exists($folder)) { return , @() }
    , @([IO.Directory]::GetFiles($folder, '*.luau', 'AllDirectories') | ForEach-Object { [IO.File]::ReadAllText($_) })
}
function Get-States($Reply) {
    (@(foreach ($d in $Reply['diff']) { "$($d['file'])=$($d['state'])" }) | Sort-Object) -join ' '
}
function Get-Tree([string]$Folder) {
    (@([IO.Directory]::GetFiles($Folder, '*', 'AllDirectories') | Where-Object { $_ -notlike '*\lock' } |
                ForEach-Object { "$_ $(Get-SwHash ([IO.File]::ReadAllBytes($_)))" } | Sort-Object)) -join "`n"
}

function Assert-True($Condition, [string]$Message = 'condition is false') {
    if (-not $Condition) { throw $Message }
}
function Assert-Equal($Expected, $Actual, [string]$Message = '') {
    $e = ConvertTo-SwJson $Expected
    $a = ConvertTo-SwJson $Actual
    if ($e -cne $a) { throw "$Message expected $e but got $a" }
}

function Test([string]$Name, [scriptblock]$Body) {
    if ($Only -and $Name -notlike "*$Only*") { return }
    $script:Root = "$($script:Temp)\t$($script:Passed + $script:Failed)"
    [void][IO.Directory]::CreateDirectory($script:Root)
    $script:Hub = New-SwHub $script:Root
    $script:ClockOffset = 0.0
    $script:ServerPort = 0
    $script:OpenLog = "$($script:Root)\opened.txt"
    try {
        & $Body
        $script:Passed++
    }
    catch {
        $script:Failed++
        Write-Host "FAIL: $Name"
        Write-Host "  $($_.Exception.Message)"
        Write-Host "  $($_.ScriptStackTrace)"
    }
}

# ---------------------------------------------------------------- the first copy and normal sync

Test 'first copy takes everything at once, without a question' {
    $a = New-Studio
    [void](Add-Script $a "$RS.A" 'a')
    [void](Add-Script $a 'ServerScriptService.B' 'b' 'Script' 'Server' @('Disabled'))
    [void](Add-Script $a "$RS.P" 'p' 'Script' 'Legacy')
    [void](Add-Script $a "$RS.P.Child" 'c' 'LocalScript')
    [void](Add-Script $a 'StarterPlayer.StarterCharacterScripts.H' 'h' 'Script' 'Client')
    Connect-Studio $a
    $reply = Sync-Studio $a
    Assert-Equal 0 $reply['diff'].Count
    Assert-Equal @('ReplicatedStorage/A.luau', 'ReplicatedStorage/P/Child.local.luau', 'ReplicatedStorage/P/init.legacy.luau',
        'ServerScriptService/B.server.luau', 'StarterCharacterScripts/H.client.luau') (Get-Scripts-On-Disk)
}

Test 'hello writes nothing, and nothing is copied before Start' {
    $reply = Send-Request 'hello' @{ client = 'w'; placeId = 111; placeName = 'My Game'; version = '1.1.1' }
    Assert-Equal 'Games\My Game' $reply['folder']
    Assert-True (-not [IO.Directory]::Exists("$($script:Root)\Games"))
    $a = New-Studio
    [void](Add-Script $a "$RS.A" 'a')
    $reply = Sync-Studio $a
    Assert-Equal 'ended' $reply['error']
    Assert-True (-not [IO.Directory]::Exists("$($script:Root)\Games"))
}

Test 'normal sync both ways after the first copy' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" '1'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.source = '2'
    Assert-Equal 'ReplicatedStorage/A.luau=studio_changed' (Get-States (Sync-Studio $a))
    Assert-Equal '1' (Get 'ReplicatedStorage/A.luau')
    Wait-Later
    [void](Sync-Studio $a)
    Assert-Equal '2' (Get 'ReplicatedStorage/A.luau')
    Assert-True ((Get-Backups) -ccontains '1')
    Put 'ReplicatedStorage/A.luau' '3'
    Wait-Later
    [void](Sync-Studio $a)
    Assert-Equal '3' $s.source
    $reply = Sync-Studio $a
    Assert-Equal 0 $reply['diff'].Count
    Assert-True ($reply['actions'] -ccontains 'Updated A in Studio')
    Assert-True ((Get-Backups) -ccontains '2')
}

Test 'a file is not sent while it may be half saved' {
    $a = New-Studio
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/A.luau' 'half'
    Assert-Equal 0 (Sync-Studio $a)['push'].Count
    Wait-Later
    Assert-Equal 1 (Sync-Studio $a)['push'].Count
}

# ---------------------------------------------------------------- the question at Start

Test 'closed without saving: the newer file survives' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'old'
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/A.luau' 'new'
    Wait-Later
    [void](Settle-Studio $a)
    Assert-Equal 'new' $s.source
    $b = New-Studio -Client 'window-b'
    $s2 = Add-Script $b "$RS.A" 'old'
    Wait-Later
    Connect-Studio $b
    $reply = Settle-Studio $b
    Assert-Equal 'ReplicatedStorage/A.luau=studio_changed' (Get-States $reply)
    Assert-True $reply['diff'][0]['choice']
    Assert-Equal 'new' (Get 'ReplicatedStorage/A.luau')
    Assert-Equal 'old' $s2.source
}

Test 'every kind of difference at Start waits, in both directions' {
    $a = New-Studio
    [void](Add-Script $a "$RS.Changed" '1')
    [void](Add-Script $a "$RS.Gone" '1')
    [void](Add-Script $a "$RS.FileChanged" '1')
    [void](Add-Script $a "$RS.FileGone" '1')
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/FileChanged.luau' '2'
    Put 'ReplicatedStorage/FileNew.luau' 'n'
    Drop 'ReplicatedStorage/FileGone.luau'
    (Get-Script $a "$RS.Changed").source = '2'
    $a.Scripts.Remove((Get-Script $a "$RS.Gone"))
    [void](Add-Script $a "$RS.New" 'n')
    Wait-Later
    Connect-Studio $a
    $before = Get-Scripts-On-Disk
    $reply = Settle-Studio $a
    $reply = Settle-Studio $a
    Assert-Equal 6 (Get-Choices $reply).Count
    Assert-Equal 0 $reply['push'].Count
    Assert-Equal $before (Get-Scripts-On-Disk)
    Assert-Equal '1' (Get 'ReplicatedStorage/Changed.luau')
}

Test 'after the question, new differences sync on their own' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" '1'
    $t = Add-Script $a "$RS.B" '1'
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/A.luau' 'mine'
    Wait-Later
    Connect-Studio $a
    [void](Sync-Studio $a)
    $t.source = '2'
    [void](Add-Script $a "$RS.C" 'c')
    $reply = Settle-Studio $a
    Assert-Equal '2' (Get 'ReplicatedStorage/B.luau')
    Assert-Equal 'c' (Get 'ReplicatedStorage/C.luau')
    Assert-Equal 1 (Get-Choices $reply).Count
}

Test 'Keep Studio and Keep file, with backups of the losing side' {
    foreach ($keep in 'studio', 'file') {
        $place = 500 + $keep.Length
        $a = New-Studio -Place $place -Name $keep
        $s = Add-Script $a "$RS.A" 'base'
        Connect-Studio $a
        [void](Sync-Studio $a)
        $s.source = 'studio text'
        Put 'ReplicatedStorage/A.luau' 'file text' $keep
        Wait-Later
        Connect-Studio $a
        $reply = Sync-Studio $a
        Assert-Equal 'ReplicatedStorage/A.luau=conflict' (Get-States $reply)
        $result = Choose-Studio $a $keep (Get-Choices $reply)
        Assert-True $result['results'][0]['ok'] (ConvertTo-SwJson $result)
        $reply = Settle-Studio $a
        $reply = Sync-Studio $a
        Assert-Equal 0 $reply['diff'].Count
        Assert-Equal "$keep text" $s.source
        Assert-Equal "$keep text" (Get 'ReplicatedStorage/A.luau' $keep)
        $loser = @{ studio = 'file text'; file = 'studio text' }[$keep]
        Assert-True ((Get-Backups $keep) -ccontains $loser) "no backup of $loser"
    }
}

Test 'a choice is refused if either side changed since it was shown' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'base'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.source = 'S1'
    Put 'ReplicatedStorage/A.luau' 'F1'
    Wait-Later
    Connect-Studio $a
    $shown = Get-Choices (Sync-Studio $a)
    Put 'ReplicatedStorage/A.luau' 'F2'
    foreach ($keep in 'studio', 'file') {
        $result = Choose-Studio $a $keep $shown
        Assert-True (-not $result['results'][0]['ok'])
    }
    Assert-Equal 'F2' (Get 'ReplicatedStorage/A.luau')
    $shown = Get-Choices (Sync-Studio $a)
    $s.source = 'S2'
    [void](Sync-Studio $a)
    foreach ($keep in 'studio', 'file') {
        Assert-True (-not (Choose-Studio $a $keep $shown)['results'][0]['ok'])
    }
    Assert-Equal 'F2' (Get 'ReplicatedStorage/A.luau')
    Assert-Equal 'S2' $s.source
}

Test 'for all: each script is checked on its own, and new ones are not included' {
    $a = New-Studio
    $x = Add-Script $a "$RS.X" '1'
    $y = Add-Script $a "$RS.Y" '1'
    $z = Add-Script $a "$RS.Z" '1'
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/X.luau' 'f'
    Put 'ReplicatedStorage/Y.luau' 'f'
    Wait-Later
    Connect-Studio $a
    $shown = Get-Choices (Sync-Studio $a)
    Put 'ReplicatedStorage/Y.luau' 'f2'
    $z.source = 'studio'
    Put 'ReplicatedStorage/Z.luau' 'file'
    [void](Sync-Studio $a)
    $result = Choose-Studio $a 'studio' $shown
    Assert-Equal @($true, $false) @($result['results'][0]['ok'], $result['results'][1]['ok'])
    Assert-Equal @('1', 'f2', 'file') @((Get 'ReplicatedStorage/X.luau'), (Get 'ReplicatedStorage/Y.luau'), (Get 'ReplicatedStorage/Z.luau'))
}

Test 'a change of script kind is one choice for two files' {
    foreach ($keep in 'studio', 'file') {
        $name = "kind $keep"
        $a = New-Studio -Place (600 + $keep.Length) -Name $name
        [void](Add-Script $a "$RS.A" 'a' 'Script' 'Server')
        Connect-Studio $a
        [void](Sync-Studio $a)
        Drop 'ReplicatedStorage/A.server.luau' $name
        Put 'ReplicatedStorage/A.local.luau' 'b' $name
        Wait-Later
        Connect-Studio $a
        $shown = Get-Choices (Sync-Studio $a)
        Assert-Equal 2 $shown.Count
        $half = Choose-Studio $a $keep @(, $shown[0])
        Assert-True (-not $half['results'][0]['ok']) 'half of a pair was accepted'
        $result = Choose-Studio $a $keep $shown
        Assert-Equal 1 $result['results'].Count
        Assert-True $result['results'][0]['ok'] (ConvertTo-SwJson $result)
        [void](Settle-Studio $a)
        $reply = Settle-Studio $a
        Assert-Equal 0 $reply['diff'].Count
        Assert-Equal 1 $a.Scripts.Count
        $expected = @{ studio = 'ReplicatedStorage/A.server.luau'; file = 'ReplicatedStorage/A.local.luau' }[$keep]
        Assert-Equal @($expected) (Get-Scripts-On-Disk $name)
    }
}

Test 'an emptied folder is a first copy, not many removals' {
    $a = New-Studio
    foreach ($i in 1..3) { [void](Add-Script $a "$RS.M$i" "$i") }
    Connect-Studio $a
    [void](Sync-Studio $a)
    foreach ($i in 1..3) { Drop "ReplicatedStorage/M$i.luau" }
    Wait-Later
    Connect-Studio $a
    $reply = Settle-Studio $a
    Assert-Equal 0 $reply['diff'].Count
    Assert-Equal 3 $a.Scripts.Count
    Assert-Equal 3 (Get-Scripts-On-Disk).Count
}

Test 'a script skipped at Start still waits when it comes back' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'saved'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.source = 'older'
    $copy = Add-Script $a "$RS.A" 'copy'
    Wait-Later
    Connect-Studio $a
    [void](Settle-Studio $a)
    $a.Scripts.Remove($copy)
    $reply = Settle-Studio $a
    Assert-Equal 'saved' (Get 'ReplicatedStorage/A.luau')
    Assert-Equal 1 (Get-Choices $reply).Count
}

function Start-KindChange($Studio, [string]$Name, $Special = @()) {
    [void](Add-Script $Studio "$RS.$Name" 'a' 'Script' 'Server' $Special)
}

Test 'a kind change during a session can be settled both ways' {
    $n = 0
    foreach ($case in 'attributes', 'many', 'studio edit') {
        foreach ($keep in 'studio', 'file') {
            $n++
            $game = "g$n"
            $a = New-Studio -Place (700 + $n) -Name $game
            $count = 1
            if ($case -eq 'many') { $count = 6 }
            $special = @()
            if ($case -eq 'attributes') { $special = @('Attributes') }
            foreach ($i in 1..$count) { Start-KindChange $a "S$i" $special }
            Connect-Studio $a
            [void](Sync-Studio $a)
            foreach ($i in 1..$count) {
                Drop "ReplicatedStorage/S$i.server.luau" $game
                Put "ReplicatedStorage/S$i.local.luau" 'b' $game
            }
            if ($case -eq 'studio edit') { $a.Scripts[0].source = 'edited in Studio' }
            Wait-Later
            $reply = Sync-Studio $a
            Assert-Equal (2 * $count) (Get-Choices $reply).Count "$case $keep : choices"
            $result = Choose-Studio $a $keep (Get-Choices $reply)
            Assert-Equal $count $result['results'].Count "$case $keep : results"
            $refused = ($case -eq 'attributes' -and $keep -eq 'file')
            Assert-Equal (-not $refused) $result['results'][0]['ok'] "$case $keep : $(ConvertTo-SwJson $result)"
            if ($refused) { continue }
            [void](Settle-Studio $a)
            $reply = Settle-Studio $a
            Assert-Equal 0 $reply['diff'].Count "$case $keep : $(Get-States $reply)"
            Assert-Equal $count $a.Scripts.Count
        }
    }
}

Test 'a script named with a dot is not mixed up with a script inside another' {
    Assert-True ((Get-SwTarget 'ReplicatedStorage/a.b.luau').Key -cne (Get-SwTarget 'ReplicatedStorage/a/b.luau').Key)
}

Test 'empty scripts sync both ways' {
    $a = New-Studio
    $s = Add-Script $a "$RS.Empty" ''
    $t = Add-Script $a "$RS.B" 'text'
    Connect-Studio $a
    [void](Sync-Studio $a)
    Assert-Equal '' (Get 'ReplicatedStorage/Empty.luau')
    $t.source = ''
    Put 'ReplicatedStorage/New.luau' ''
    [void](Settle-Studio $a)
    Assert-Equal '' (Get 'ReplicatedStorage/B.luau')
    Assert-Equal '' (Get-Script $a "$RS.New").source
    Assert-Equal 0 (Sync-Studio $a)['diff'].Count
}

Test 'a file that cannot be written or read is shown in Studio' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" '1'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $path = (Get-Folder) + '\ReplicatedStorage\A.luau'
    $held = New-Object IO.FileStream($path, 'Open', 'Read', 'Read')  # others may read, not replace
    try {
        $s.source = '2'
        $reply = Settle-Studio $a
        Assert-True ($reply['diff'][0]['note'] -like 'could not write the file*') (ConvertTo-SwJson $reply['diff'])
    }
    finally { $held.Close() }
    [void](Sync-Studio $a)
    Assert-Equal '2' (Get 'ReplicatedStorage/A.luau')
    $held = New-Object IO.FileStream($path, 'Open', 'Read', 'None')
    try {
        $reply = Sync-Studio $a
        Assert-True (@($reply['problems'] | Where-Object { $_ -like '*cannot be read*' }).Count -eq 1)
    }
    finally { $held.Close() }
}

Test 'words at Start take no side; words during work say what changed' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" '1'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.source = '2'
    Wait-Later
    Connect-Studio $a
    $d = (Sync-Studio $a)['diff'][0]
    Assert-Equal 'Studio and your file are not the same' $d['label']
    Assert-True ($d['saved'] -cmatch '^today \d\d:\d\d$') $d['saved']
    [void](Choose-Studio $a 'studio' (Get-Choices $a.Last))
    [void](Sync-Studio $a)
    $s.source = '3'
    Put 'ReplicatedStorage/A.luau' '4'
    $d = (Sync-Studio $a)['diff'][0]
    Assert-Equal 'Changed in Studio and in your file' $d['label']
}

# ---------------------------------------------------------------- guards

Test 'many removals become a question, both ways' {
    $a = New-Studio
    foreach ($i in 1..6) { [void](Add-Script $a "$RS.M$i" "$i") }
    Connect-Studio $a
    [void](Sync-Studio $a)
    foreach ($i in 1..6) { Drop "ReplicatedStorage/M$i.luau" }
    $reply = Settle-Studio $a
    Assert-Equal 6 (Get-Choices $reply).Count
    Assert-Equal 6 $a.Scripts.Count
    Assert-True (Choose-Studio $a 'file' (Get-Choices $reply))['results'][0]['ok']
    [void](Settle-Studio $a)
    Assert-Equal 0 $a.Scripts.Count
    Assert-True ((Get-Backups) -ccontains '6')

    $b = New-Studio -Place 222 -Name 'Other'
    foreach ($i in 1..6) { [void](Add-Script $b "$RS.M$i" "$i") }
    Connect-Studio $b
    [void](Sync-Studio $b)
    $b.Scripts.Clear()
    $reply = Settle-Studio $b
    Assert-Equal 6 (Get-Choices $reply).Count
    Assert-Equal 6 (Get-Scripts-On-Disk 'Other').Count
    $result = Choose-Studio $b 'studio' (Get-Choices $reply)
    Assert-Equal 6 $result['results'].Count
    Assert-Equal 0 (Get-Scripts-On-Disk 'Other').Count
}

Test 'one removal goes through after a short wait' {
    $a = New-Studio
    [void](Add-Script $a "$RS.A" 'a')
    Connect-Studio $a
    [void](Sync-Studio $a)
    Drop 'ReplicatedStorage/A.luau'
    Assert-Equal 0 (Sync-Studio $a)['push'].Count
    Wait-Later
    [void](Sync-Studio $a)
    Assert-Equal 0 $a.Scripts.Count
}

Test 'special settings are never removed from files' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'a' 'Script' 'Server' @('Attributes', 'Tags')
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/A.server.luau' 'edited'
    Wait-Later
    [void](Settle-Studio $a)
    Assert-Equal 'edited' $s.source
    [void](Sync-Studio $a)
    Drop 'ReplicatedStorage/A.server.luau'
    $reply = Settle-Studio $a
    Assert-Equal 1 $a.Scripts.Count
    $result = Choose-Studio $a 'file' (Get-Choices $reply)
    Assert-True (-not $result['results'][0]['ok'])
    Assert-True (Choose-Studio $a 'studio' (Get-Choices $reply))['results'][0]['ok']
    Assert-Equal 'edited' (Get 'ReplicatedStorage/A.server.luau')
}

Test 'a duplicate that is removed leaves the original text' {
    $a = New-Studio
    [void](Add-Script $a "$RS.A" 'original')
    Connect-Studio $a
    [void](Sync-Studio $a)
    $copy = Add-Script $a "$RS.A" 'original'
    [void](Sync-Studio $a)
    $copy.source = 'edited copy'
    [void](Sync-Studio $a)
    $a.Scripts.Remove($copy)
    [void](Settle-Studio $a)
    $reply = Settle-Studio $a
    Assert-Equal 0 $reply['diff'].Count
    Assert-Equal 'original' (Get 'ReplicatedStorage/A.luau')
}

Test 'skipped scripts never remove files' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'a' 'Script' 'Server'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.context = 'Plugin'
    $reply = Settle-Studio $a
    Assert-Equal 0 $reply['diff'].Count
    Assert-True ($reply['problems'].Count -gt 0)
    Assert-Equal 'a' (Get 'ReplicatedStorage/A.server.luau')
}

Test 'names that cannot be files are skipped with a reason' {
    $a = New-Studio
    $bad = @('..', 'a/b', 'c:\x', 'CON', 'nul.txt', 'COM1', 'end.', 'end ', 'x.server', 'init', 'y.plugin', ('z' * 200))
    foreach ($name in $bad) {
        [void]$a.Scripts.Add(@{ path = [string[]]@($RS, $name); class = 'ModuleScript'; context = $null; special = [string[]]@(); source = 'x'; sent = $null })
    }
    Connect-Studio $a
    $reply = Sync-Studio $a
    Assert-Equal $bad.Count $reply['problems'].Count
    Assert-Equal 0 ([IO.Directory]::GetFiles($script:Temp, '*.luau', 'AllDirectories') | Where-Object { $_ -like "$($script:Root)*" } | Measure-Object).Count
}

Test 'capital-letter clashes are reported, not merged' {
    $a = New-Studio
    foreach ($p in "$RS.Name", "$RS.name", "$RS.Dir.a", "$RS.dir.b") { [void](Add-Script $a $p $p) }
    Connect-Studio $a
    $reply = Sync-Studio $a
    Assert-Equal 0 $reply['diff'].Count
    Assert-Equal 2 @($reply['problems'] | Where-Object { $_ -like '*capital letters*' }).Count
    Assert-Equal 0 (Get-Scripts-On-Disk).Count
}

Test 'Thai names, text, brackets and line endings' {
    $a = New-Studio -Name "$Thai [1]"
    $s = Add-Script $a "$RS.$Thai.$Thai [2]" $ThaiText
    Connect-Studio $a
    [void](Sync-Studio $a)
    $rel = "ReplicatedStorage/$Thai/$Thai [2].luau"
    Assert-Equal $ThaiText (Get $rel "$Thai [1]")
    Put $rel ($ThaiText.Replace("`n", "`r`n")) "$Thai [1]"
    Wait-Later
    Assert-Equal 0 (Sync-Studio $a)['diff'].Count
    Put $rel "$ThaiText-- $Thai`r`n" "$Thai [1]"
    Wait-Later
    [void](Sync-Studio $a)
    Assert-Equal "$ThaiText-- $Thai`n" $s.source
}

Test 'text that looks like a date or a number stays text' {
    $a = New-Studio
    $text = '\/Date(123)\/ 2024-01-01T00:00:00Z 1e5 {"a":[1]}'
    $s = Add-Script $a "$RS.A" $text
    Connect-Studio $a
    [void](Sync-Studio $a)
    Assert-Equal $text (Get 'ReplicatedStorage/A.luau')
}

Test 'bad files are not sent and say why' {
    $a = New-Studio
    Connect-Studio $a
    [void](Sync-Studio $a)
    Put 'ReplicatedStorage/bom.luau' "$([char]0xFEFF)x"
    [IO.File]::WriteAllBytes((Get-Folder) + '\ReplicatedStorage\bin.luau', [byte[]](0xFF, 0xFE))
    Put 'ReplicatedStorage/long.luau' ('x' * 200000)
    Put 'ReplicatedStorage/two.luau' '1'
    Put 'ReplicatedStorage/two.server.luau' '2'
    Put 'ReplicatedStorage/lonely/init.luau' '1'
    Put 'ReplicatedStorage/ok.luau' "a`r`nb"
    Wait-Later
    $reply = Sync-Studio $a
    Assert-Equal 1 $reply['push'].Count
    Assert-Equal "a`nb" $reply['push'][0]['source']
    Assert-Equal 6 @($reply['diff'] | Where-Object { $_['note'] }).Count
}

# ---------------------------------------------------------------- many places and windows

Test 'two places work side by side, each in its own folder' {
    $a = New-Studio -Place 1 -Name 'Same'
    $b = New-Studio -Place 2 -Client 'window-b' -Name 'Same'
    $sa = Add-Script $a "$RS.A" 'from 1'
    $sb = Add-Script $b "$RS.A" 'from 2'
    Connect-Studio $a
    Connect-Studio $b
    [void](Sync-Studio $a)
    [void](Sync-Studio $b)
    Assert-Equal 'from 1' (Get 'ReplicatedStorage/A.luau' 'Same')
    Assert-Equal 'from 2' (Get 'ReplicatedStorage/A.luau' 'Same (2)')
    Put 'ReplicatedStorage/A.luau' 'edit 2' 'Same (2)'
    Wait-Later
    [void](Sync-Studio $a)
    [void](Sync-Studio $b)
    Assert-Equal @('from 1', 'edit 2') @($sa.source, $sb.source)
}

Test 'a renamed place or folder keeps its files' {
    $a = New-Studio
    [void](Add-Script $a "$RS.A" 'a')
    Connect-Studio $a
    [void](Sync-Studio $a)
    $a.Name = 'Renamed'
    Wait-Later
    Assert-Equal 'Games\My Game' (Start-Studio $a)['folder']
    [IO.Directory]::Move((Get-Folder), (Get-Folder 'Moved by hand'))
    Wait-Later
    Assert-Equal 'Games\Moved by hand' (Start-Studio $a)['folder']
}

Test 'copied or damaged folders are refused' {
    $a = New-Studio
    Connect-Studio $a
    [void][IO.Directory]::CreateDirectory((Get-Folder 'Copy') + '\.script-watch')
    [IO.File]::Copy((Get-Folder) + '\.script-watch\place.json', (Get-Folder 'Copy') + '\.script-watch\place.json')
    $reply = Start-Studio $a
    Assert-Equal 'folders' $reply['error']
    [IO.File]::WriteAllText((Get-Folder 'Copy') + '\.script-watch\place.json', 'broken')
    Assert-True (Start-Studio $a).ContainsKey('token')
    $new = New-Studio -Place 999 -Name 'New'
    Assert-Equal 'folders' (Start-Studio $new)['error']
    Assert-True (-not [IO.Directory]::Exists((Get-Folder 'New')))
}

Test 'folder names are safe' {
    Assert-Equal 'Game 7' (Get-SwNewFolderName $script:Root 'CON' 7)
    Assert-Equal 'Game 7' (Get-SwNewFolderName $script:Root ' .. ' 7)
    Assert-Equal 'a b c' (Get-SwNewFolderName $script:Root 'a/b\c' 7)
    Assert-Equal 50 (Get-SwNewFolderName $script:Root ('n' * 90) 7).Length
    Assert-Equal 'My Obby' (Get-SwNewFolderName $script:Root 'My Obby.rbxl' 7)
    Assert-Equal 'My Obby' (Get-SwNewFolderName $script:Root 'My Obby.RBXLX' 7)
    Assert-Equal 'a.rbxl b' (Get-SwNewFolderName $script:Root 'a.rbxl b' 7)
    Assert-Equal 'Game 7' (Get-SwNewFolderName $script:Root '.rbxl' 7)
}

Test 'the folder disappearing ends the session and removes nothing' {
    $a = New-Studio
    [void](Add-Script $a "$RS.A" 'a')
    Connect-Studio $a
    [void](Sync-Studio $a)
    [IO.Directory]::Delete((Get-Folder), $true)
    Wait-Later 1
    Assert-Equal 'folder_gone' (Sync-Studio $a)['error']
    Assert-Equal 1 $a.Scripts.Count
    Assert-True (-not [IO.Directory]::Exists((Get-Folder)))
}

Test 'a second window is refused, and asks again after taking over' {
    $a = New-Studio
    [void](Add-Script $a "$RS.X" 'new')
    Connect-Studio $a
    [void](Sync-Studio $a)
    $b = New-Studio -Client 'window-b'
    [void](Add-Script $b "$RS.X" 'stale')
    Assert-Equal 'busy' (Start-Studio $b)['error']
    Assert-Equal 'busy' (Sync-Studio $b)['error']
    Wait-Later
    Connect-Studio $b
    $reply = Settle-Studio $b
    Assert-Equal 1 (Get-Choices $reply).Count
    Assert-Equal 'new' (Get 'ReplicatedStorage/X.luau')
    Assert-Equal 'busy' (Sync-Studio $a)['error']
}

Test 'Stop frees the place at once' {
    $a = New-Studio
    Connect-Studio $a
    Assert-True (Send-Request 'stop' (New-Body $a))['ok']
    Assert-Equal 'ended' (Sync-Studio $a)['error']
    Assert-True (Start-Studio (New-Studio -Client 'window-b')).ContainsKey('token')
}

Test 'a restarted program asks again' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" '1'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.source = '2'
    $script:Hub = New-SwHub $script:Root
    Assert-Equal 'ended' (Sync-Studio $a)['error']
    Connect-Studio $a
    $reply = Settle-Studio $a
    Assert-Equal 1 (Get-Choices $reply).Count
    Assert-Equal '1' (Get 'ReplicatedStorage/A.luau')
}

Test 'unsaved places and other versions are refused' {
    Assert-Equal 'unsaved' (Start-Studio (New-Studio -Place 0))['error']
    $reply = Send-Request 'start' @{ client = 'w'; placeId = 5; placeName = 'x'; version = '1.0.0' }
    Assert-Equal 'version' $reply['error']
    $reply = Send-Request 'hello' @{ client = 'w'; placeId = 5; placeName = 'x'; version = '1.0.0' }
    Assert-True ($reply['message'] -like '*1.0.0*restart Studio*')
    Assert-True (-not [IO.Directory]::Exists("$($script:Root)\Games"))
}

Test 'Open folder opens only the folder of this place' {
    $a = New-Studio
    Connect-Studio $a
    $body = New-Body $a
    $body.path = 'C:\Windows'
    Assert-True (Send-Request 'open' $body)['ok']
    Assert-Equal ((Get-Folder) + "`n") ([IO.File]::ReadAllText($script:OpenLog))
    $body.token = 'wrong'
    Assert-Equal 'ended' (Send-Request 'open' $body)['error']
}

Test 'status reads only, and says when it does not know' {
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'a'
    Connect-Studio $a
    [void](Sync-Studio $a)
    $s.source = 'b'
    [void](Sync-Studio $a)
    $before = Get-Tree $script:Root
    $status = Get-SwStatus $script:Root
    Assert-Equal $before (Get-Tree $script:Root)
    Assert-True $status.games[0].studioConnected
    Assert-Equal 'studio_changed' $status.games[0].differences[0].state
    Wait-Later 100
    $status = Get-SwStatus $script:Root
    Assert-True (-not $status.games[0].studioConnected)
    Assert-True ($null -eq $status.games[0].differences)
}

Test 'a very long path is reported, not a crash' {
    $a = New-Studio
    $deep = $RS + ('.' + ('d' * 100)) * 4
    [void](Add-Script $a "$deep.A" 'x')
    [void](Add-Script $a "$RS.ok" 'y')
    Connect-Studio $a
    $reply = Sync-Studio $a
    Assert-Equal 'y' (Get 'ReplicatedStorage/ok.luau')
    Assert-True ($reply['diff'][0]['note'] -like 'could not write the file*') (ConvertTo-SwJson $reply['diff'])
}

# ---------------------------------------------------------------- links

function New-Junction([string]$Path, [string]$Target) {
    [void](New-Item -ItemType Junction -Path $Path -Value $Target)
    [void]$script:Links.Add($Path)
}

Test 'a linked folder inside a game is never written' {
    $outside = "$($script:Root)\outside"
    [void][IO.Directory]::CreateDirectory($outside)
    [IO.File]::WriteAllText("$outside\secret.luau", 'secret')
    $a = New-Studio
    Connect-Studio $a
    [void][IO.Directory]::CreateDirectory((Get-Folder) + '\ReplicatedStorage')
    New-Junction ((Get-Folder) + '\ReplicatedStorage\out') $outside
    $s = Add-Script $a "$RS.out.secret" 'overwrite'
    [void](Add-Script $a "$RS.out.more" 'more')
    [void](Settle-Studio $a)
    Assert-Equal 'secret' ([IO.File]::ReadAllText("$outside\secret.luau"))
    Assert-Equal 1 ([IO.Directory]::GetFiles($outside)).Count
    Assert-Equal 'overwrite' $s.source
}

Test 'a linked Games folder is refused' {
    $outside = "$($script:Root)\elsewhere"
    [void][IO.Directory]::CreateDirectory($outside)
    New-Junction "$($script:Root)\Games" $outside
    Assert-Equal 'link' (Start-Studio (New-Studio))['error']
    Assert-Equal 0 ([IO.Directory]::GetFileSystemEntries($outside)).Count
}

# ---------------------------------------------------------------- the plugin installer

Test 'the plugin is added, updated, and never replaces another file' {
    $plugins = "$($script:Root)\Plugins $Thai [x]"
    $source = "$Source\app\ScriptWatch.lua"
    Assert-Equal 'added' (Install-SwPlugin $source $plugins)
    Assert-Equal 'same' (Install-SwPlugin $source $plugins)
    [IO.File]::WriteAllText("$plugins\ScriptWatch.lua", '-- Script Watch: older')
    Assert-Equal 'updated' (Install-SwPlugin $source $plugins)
    [IO.File]::WriteAllText("$plugins\ScriptWatch.lua", '-- mine')
    Assert-Equal 'foreign' (Install-SwPlugin $source $plugins)
    Assert-Equal '-- mine' ([IO.File]::ReadAllText("$plugins\ScriptWatch.lua"))
}

Test 'the same version everywhere, and ASCII scripts' {
    Assert-Equal '1.1.1' $script:Version
    Assert-True ([IO.File]::ReadAllText("$Source\app\ScriptWatch.lua").Contains('local VERSION = "1.1.1"'))
    Assert-True ([IO.File]::ReadAllText("$Source\Start Script Watch.cmd").Contains('set "SW_VERSION=1.1.1"'))
    foreach ($file in "$Helper", "$Source\Start Script Watch.cmd", "$Source\tools\build_release.ps1", "$PSCommandPath") {
        $bytes = [IO.File]::ReadAllBytes($file)
        Assert-True (@($bytes | Where-Object { $_ -gt 127 }).Count -eq 0) "not ASCII: $file"
    }
}

# ---------------------------------------------------------------- over the network, with the real program

$Shell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

function Get-FreePort {
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $free = $listener.LocalEndpoint.Port
    $listener.Stop()
    $free
}

# Starts a program with its own LOCALAPPDATA, so the real Studio folder is never touched.
function Start-Program([string]$File, [string]$Arguments) {
    $info = New-Object Diagnostics.ProcessStartInfo($File, $Arguments)
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardInput = $true
    $info.StandardOutputEncoding = New-Object Text.UTF8Encoding($false)
    $info.CreateNoWindow = $true
    $info.EnvironmentVariables['LOCALAPPDATA'] = "$($script:Root)\AppData"
    $process = [Diagnostics.Process]::Start($info)
    [void]$script:Processes.Add($process)
    $process
}

function Wait-Server([int]$ToPort) {
    foreach ($i in 1..100) {
        if (Test-SwRunning $ToPort) { return }
        Start-Sleep -Milliseconds 100
    }
    throw 'the program did not start'
}

function Stop-Program($Process) {
    if (-not $Process.HasExited) {
        # /T: the .cmd file has a PowerShell child. Only this process and its children.
        & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $Process.Id | Out-Null
        [void]$Process.WaitForExit(5000)
    }
}

$script:HttpRoot = "$($script:Temp)\http $Thai (1) [x]"
[void][IO.Directory]::CreateDirectory($script:HttpRoot)
$HttpPort = Get-FreePort
$script:Root = $script:HttpRoot
$server = Start-Program $Shell "-NoProfile -ExecutionPolicy Bypass -File `"$Helper`" start -Root `"$($script:HttpRoot)`" -Port $HttpPort -TestSettle 0 -TestOpenLog `"$($script:Temp)\open.txt`""
Wait-Server $HttpPort

function HttpTest([string]$Name, [scriptblock]$HttpBody) {
    Test $Name {
        $script:ServerPort = $HttpPort
        $script:Root = $script:HttpRoot
        & $HttpBody
    }
}

HttpTest 'full round trip over the network' {
    $a = New-Studio
    $s = Add-Script $a "$RS.$Thai" $ThaiText
    Connect-Studio $a
    Assert-Equal 0 (Sync-Studio $a)['diff'].Count
    Assert-Equal $ThaiText (Get "ReplicatedStorage/$Thai.luau")
    Put 'ServerScriptService/New.server.luau' 'print(1)'
    [void](Sync-Studio $a)
    Assert-Equal 'print(1)' (Get-Script $a 'ServerScriptService.New').source
    Assert-Equal 0 (Sync-Studio $a)['diff'].Count
    Assert-True (Send-Request 'stop' (New-Body $a))['ok']
}

HttpTest 'requests that are refused' {
    $body = [Text.Encoding]::ASCII.GetBytes('{"client":"c","placeId":1,"placeName":"x"}')
    $good = "POST /sw/v2/hello HTTP/1.1`r`nHost: localhost:$HttpPort`r`nX-Script-Watch: 1`r`nContent-Length: $($body.Length)"
    Assert-Equal 200 (Send-Raw $HttpPort $good $body).Status
    Assert-Equal 200 (Send-Raw $HttpPort $good.Replace("localhost:$HttpPort", "127.0.0.1:$HttpPort") $body).Status
    $cases = @(
        @(403, $good.Replace("localhost:$HttpPort", 'evil.example'), $body),
        @(403, $good.Replace("localhost:$HttpPort", "localhost:1"), $body),
        @(403, $good.Replace("`r`nX-Script-Watch: 1", ''), $body),
        @(403, "$good`r`nOrigin: http://localhost", $body),
        @(400, "$good`r`nHost: localhost:$HttpPort", $body),
        @(413, $good.Replace("Length: $($body.Length)", 'Length: 16777217'), (New-Object byte[] 0)),
        @(411, $good.Replace("Length: $($body.Length)", 'Length: -1'), (New-Object byte[] 0)),
        @(411, "$good`r`nTransfer-Encoding: chunked", $body),
        @(404, $good.Replace('/sw/v2/hello', '/sw/v1/hello'), $body),
        @(501, $good.Replace('POST', 'GET'), $body))
    foreach ($case in $cases) {
        Assert-Equal $case[0] (Send-Raw $HttpPort $case[1] $case[2]).Status $case[1]
    }
    foreach ($text in 'not json', '[1]', '{"client":1,"placeId":true,"placeName":"x"}', '{"client":"c","placeId":1.5,"placeName":"x"}') {
        $bytes = [Text.Encoding]::ASCII.GetBytes($text)
        Assert-Equal 400 (Send-Raw $HttpPort $good.Replace("Length: $($body.Length)", "Length: $($bytes.Length)") $bytes).Status $text
    }
    $bytes = [Text.Encoding]::ASCII.GetBytes('{"client":"c","placeId":1.38271623456789e+14,"placeName":"x"}')
    Assert-Equal 200 (Send-Raw $HttpPort $good.Replace("Length: $($body.Length)", "Length: $($bytes.Length)") $bytes).Status
}

HttpTest 'an idle connection does not hold up others' {
    $idle = New-Object Net.Sockets.TcpClient
    $idle.Connect([Net.IPAddress]::Loopback, $HttpPort)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Assert-True (Test-SwRunning $HttpPort)
    Assert-True ($watch.ElapsedMilliseconds -lt 2000)
    $idle.Close()
}

HttpTest 'it listens on this PC only' {
    $found = @([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object { $_.Port -eq $HttpPort })
    Assert-Equal 1 $found.Count
    Assert-Equal '127.0.0.1' $found[0].Address.ToString()
}

HttpTest 'speed: 500 scripts, 5 MB' {
    $a = New-Studio -Place 4242 -Name 'Big'
    $filler = ("local x = 1 -- some text here`n" * 350).Substring(0, 10400)
    foreach ($i in 1..500) { [void](Add-Script $a "ServerStorage.Folder$($i % 20).Script$i" "$filler$i") }
    Connect-Studio $a
    foreach ($label in 'first copy', 'full report again', 'no change') {
        if ($label -ne 'no change') { foreach ($s in $a.Scripts) { $s.sent = $null } }
        $counts = @{}
        $sources = New-Object 'Collections.Generic.List[object]'
        $manifest = New-Object 'Collections.Generic.List[object]'
        foreach ($s in $a.Scripts) {
            $manifest.Add(@{ path = $s.path; class = $s.class; special = $s.special })
            if ($label -ne 'no change') { $sources.Add(@{ path = $s.path; source = $s.source }) }
        }
        $body = New-Body $a
        $body.scripts = $sources
        $body.manifest = $manifest
        $json = ConvertTo-SwJson $body
        $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
        $head = "POST /sw/v2/sync HTTP/1.1`r`nHost: localhost:$HttpPort`r`nX-Script-Watch: 1`r`nContent-Length: $($bytes.Length)"
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $response = Send-Raw $HttpPort $head $bytes
        $seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 2)
        Assert-Equal 200 $response.Status
        Assert-Equal 500 (ConvertFrom-SwJson $response.Body)['count']
        Write-Host "  speed, $label : $seconds s ($([Math]::Round($bytes.Length / 1MB, 1)) MB sent)"
        # The first copy creates 500 files; antivirus scanning makes it slower.
        if ($label -ne 'first copy') { Assert-True ($seconds -lt 2) "$label took $seconds s" }
    }
}

HttpTest 'speed: keep for all with 500 differences' {
    foreach ($keep in 'studio', 'file') {
        $a = New-Studio -Place (5000 + $keep.Length) -Name "many $keep"
        foreach ($i in 1..500) { [void](Add-Script $a "ServerStorage.S$i" "one $i") }
        Connect-Studio $a
        [void](Sync-Studio $a)
        foreach ($s in $a.Scripts) { $s.source = "two $($s.source)" }
        Connect-Studio $a
        $reply = Sync-Studio $a
        $items = Get-Choices $reply
        Assert-Equal 500 $items.Count
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $result = Choose-Studio $a $keep $items
        Write-Host "  speed, keep $keep for all, 500 scripts : $([Math]::Round($watch.Elapsed.TotalSeconds, 2)) s"
        Assert-Equal 500 @($result['results'] | Where-Object { $_['ok'] }).Count
    }
}

Test 'status exit codes: 2 unknown, 0 same, 1 different' {
    function Invoke-Status {
        [void](& $Shell -NoProfile -ExecutionPolicy Bypass -File $Helper status -Root $script:Root)
        $LASTEXITCODE
    }
    Assert-Equal 2 (Invoke-Status)
    $a = New-Studio
    $s = Add-Script $a "$RS.A" 'a'
    Connect-Studio $a
    [void](Sync-Studio $a)
    Assert-Equal 0 (Invoke-Status)
    $s.source = 'b'
    [void](Sync-Studio $a)
    Assert-Equal 1 (Invoke-Status)
}

HttpTest 'status command, as text and JSON' {
    $out = (& $Shell -NoProfile -ExecutionPolicy Bypass -File $Helper status -Json -Root $script:HttpRoot) -join "`n"
    $status = ConvertFrom-SwJson $out
    Assert-Equal '1.1.1' $status['version']
    Assert-True ($status['games'].Count -ge 2)
    $text = (& $Shell -NoProfile -ExecutionPolicy Bypass -File $Helper status -Root $script:HttpRoot) -join "`n"
    Assert-True ($text -like '*PlaceId 4242*')
    Assert-Equal 'Script Watch 1.1.1' ((& $Shell -NoProfile -ExecutionPolicy Bypass -File $Helper version) -join '')
}

Stop-Program $server

# ---------------------------------------------------------------- the .cmd file

function New-Release([string]$Folder) {
    [void][IO.Directory]::CreateDirectory("$Folder\app")
    [IO.File]::Copy("$Source\Start Script Watch.cmd", "$Folder\Start Script Watch.cmd")
    [IO.File]::Copy($Helper, "$Folder\app\ScriptWatch.ps1")
    [IO.File]::Copy("$Source\app\ScriptWatch.lua", "$Folder\app\ScriptWatch.lua")
}

function Start-Cmd([string]$Folder) {
    Start-Program "$env:SystemRoot\System32\cmd.exe" "/d /s /c `"`"$Folder\Start Script Watch.cmd`"`""
}

Test 'the .cmd file: odd folder names, install, run, and a second start' {
    foreach ($name in "plain", "My Games (1) & [x] $Thai 'q' !") {
        $folder = "$($script:Root)\$name"
        New-Release $folder
        $free = Get-FreePort
        [IO.File]::WriteAllText("$folder\port.txt", "$free")
        $first = Start-Cmd $folder
        try {
            Wait-Server $free
            Assert-True ([IO.File]::Exists("$($script:Root)\AppData\Roblox\Plugins\ScriptWatch.lua")) "plugin not installed for $name"
            Assert-True ([IO.Directory]::Exists("$folder\Games")) "no Games folder for $name"
            $second = Start-Cmd $folder
            $second.StandardInput.WriteLine('')
            $second.StandardInput.Close()
            Assert-True ($second.WaitForExit(20000)) 'the second copy did not close'
            Assert-True ($second.StandardOutput.ReadToEnd() -like '*already running*')
        }
        finally { Stop-Program $first }
    }
}

Test 'the .cmd file: not extracted, and another program on the port' {
    $folder = "$($script:Root)\alone"
    [void][IO.Directory]::CreateDirectory($folder)
    [IO.File]::Copy("$Source\Start Script Watch.cmd", "$folder\Start Script Watch.cmd")
    $p = Start-Cmd $folder
    $p.StandardInput.Close()
    Assert-True ($p.WaitForExit(20000))
    Assert-True ($p.StandardOutput.ReadToEnd() -like '*Extract the zip first*')

    $folder = "$($script:Root)\taken"
    New-Release $folder
    $other = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $other.Start()
    try {
        [IO.File]::WriteAllText("$folder\port.txt", "$($other.LocalEndpoint.Port)")
        $p = Start-Cmd $folder
        $p.StandardInput.Close()
        Assert-True ($p.WaitForExit(20000))
        Assert-True ($p.StandardOutput.ReadToEnd() -like '*Another program is using port*')
        Assert-True (-not [IO.File]::Exists("$($script:Root)\AppData\Roblox\Plugins\ScriptWatch.lua"))
    }
    finally { $other.Stop() }
}

Test 'the release zip' {
    $out = "$($script:Root)\dist $Thai"
    [void](& $Shell -NoProfile -ExecutionPolicy Bypass -File "$Source\tools\build_release.ps1" -OutDir $out)
    $zipPath = "$out\ScriptWatch-for-Roblox-1.1.1-windows.zip"
    Assert-True ([IO.File]::Exists($zipPath)) 'no zip'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
    $names = @($zip.Entries | ForEach-Object { $_.FullName } | Sort-Object -CaseSensitive)
    $zip.Dispose()
    Assert-Equal @(@('ScriptWatch/LICENSE.txt', 'ScriptWatch/Read me first.txt', 'ScriptWatch/Start Script Watch.cmd',
        'ScriptWatch/app/ScriptWatch.lua', 'ScriptWatch/app/ScriptWatch.ps1') | Sort-Object -CaseSensitive) $names
}

Test 'a final build needs both download links' {
    $copy = "$($script:Root)\copy"
    New-Release $copy
    [void][IO.Directory]::CreateDirectory("$copy\tools")
    foreach ($f in 'tools\build_release.ps1', 'store-listing.md', 'LICENSE', 'Read me first.txt') { [IO.File]::Copy("$Source\$f", "$copy\$f") }
    $zip = "$copy\dist\ScriptWatch-for-Roblox-1.1.1-windows.zip"
    function Invoke-Build {
        [void](& $Shell -NoProfile -ExecutionPolicy Bypass -File "$copy\tools\build_release.ps1" -Final)
        $LASTEXITCODE
    }
    function Set-Link([string]$File, [string]$Old, [string]$New) {
        [IO.File]::WriteAllText("$copy\$File", [IO.File]::ReadAllText("$copy\$File").Replace($Old, $New))
    }
    $url = 'https://github.com/Punt-Deltatech/script-watch/releases/latest'
    # Start from placeholders, whatever the real files hold.
    Set-Link 'app\ScriptWatch.lua' "local HELPER_URL = `"$url`"" 'local HELPER_URL = "[DOWNLOAD-LINK]"'
    if (-not [IO.File]::ReadAllText("$copy\store-listing.md").Contains('[DOWNLOAD-LINK]')) { [IO.File]::AppendAllText("$copy\store-listing.md", '[DOWNLOAD-LINK]') }
    Assert-Equal 1 (Invoke-Build)
    Set-Link 'app\ScriptWatch.lua' 'local HELPER_URL = "[DOWNLOAD-LINK]"' "local HELPER_URL = `"$url`""
    Assert-Equal 1 (Invoke-Build)
    Assert-True (-not [IO.File]::Exists($zip))
    Set-Link 'store-listing.md' '[DOWNLOAD-LINK]' $url
    Assert-Equal 0 (Invoke-Build)
    Assert-True ([IO.File]::Exists($zip))
}

# ---------------------------------------------------------------- clean up

foreach ($process in $script:Processes) { Stop-Program $process }
foreach ($link in $script:Links) { if ([IO.Directory]::Exists($link)) { [IO.Directory]::Delete($link) } }
try { [IO.Directory]::Delete("\\?\$($script:Temp)", $true) }
catch { try { [IO.Directory]::Delete($script:Temp, $true) } catch { Write-Host "Left behind: $($script:Temp)" } }

Write-Host "$($script:Passed) passed, $($script:Failed) failed"
exit $(if ($script:Failed) { 1 } else { 0 })
