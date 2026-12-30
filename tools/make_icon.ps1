# Draws assets\icon-512.png: two arrows between a file and a block.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\make_icon.ps1
# This file must stay ASCII only.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$folder = [IO.Path]::GetDirectoryName($PSScriptRoot) + '\assets'
[void][IO.Directory]::CreateDirectory($folder)

function New-Brush([int]$R, [int]$G, [int]$B) { New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb($R, $G, $B)) }
function Add-Shape($Brush, [int[]]$Numbers) {
    $points = for ($i = 0; $i -lt $Numbers.Length; $i += 2) { New-Object Drawing.Point($Numbers[$i], $Numbers[$i + 1]) }
    $graphics.FillPolygon($Brush, [Drawing.Point[]]$points)
}

$bitmap = New-Object Drawing.Bitmap(512, 512)
$graphics = [Drawing.Graphics]::FromImage($bitmap)
$graphics.SmoothingMode = 'AntiAlias'
$graphics.Clear([Drawing.Color]::Transparent)

$graphics.FillEllipse((New-Brush 32 48 74), 0, 0, 511, 511)

# The file, with a folded corner and lines of text.
Add-Shape (New-Brush 245 247 250) @(62, 160, 144, 160, 188, 204, 188, 352, 62, 352)
Add-Shape (New-Brush 176 188 204) @(144, 160, 188, 204, 144, 204)
$line = New-Brush 90 108 136
foreach ($row in @(@(84, 230, 78), @(100, 260, 66), @(100, 290, 50), @(84, 320, 70))) {
    $graphics.FillRectangle($line, $row[0], $row[1], $row[2], 13)
}

# The block: a straight front with a top and a side.
Add-Shape (New-Brush 255 176 59) @(322, 216, 426, 216, 426, 340, 322, 340)
Add-Shape (New-Brush 255 205 122) @(322, 216, 356, 182, 460, 182, 426, 216)
Add-Shape (New-Brush 204 130 30) @(426, 216, 460, 182, 460, 306, 426, 340)

# Two arrows: to the block, and back to the file.
$arrow = New-Brush 110 214 150
Add-Shape $arrow @(206, 204, 266, 204, 266, 180, 308, 219, 266, 258, 266, 234, 206, 234)
$arrow = New-Brush 120 188 255
Add-Shape $arrow @(304, 292, 244, 292, 244, 268, 202, 307, 244, 346, 244, 322, 304, 322)

$bitmap.Save("$folder\icon-512.png", [Drawing.Imaging.ImageFormat]::Png)
$graphics.Dispose()
$bitmap.Dispose()
Write-Host "Saved $folder\icon-512.png"
