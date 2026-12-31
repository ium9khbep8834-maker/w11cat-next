param(
    [string]$In = "full.png",
    [string]$Out = "crop.png",
    [int]$Pad = 4
)
# 从整屏截图中自动裁出开始菜单面板（按浅色像素直方图），
# 只输出开始菜单本身，避免把桌面图标或其它窗口内容带进截图。
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$src = [System.Drawing.Bitmap]::FromFile((Resolve-Path $In).Path)
$w = $src.Width; $h = $src.Height
$maxX = [int]($w * 0.95); $maxY = $h - 70

$colCount = New-Object 'int[]' $maxX
$rowCount = New-Object 'int[]' $maxY
for ($y = 0; $y -lt $maxY; $y += 2) {
    for ($x = 0; $x -lt $maxX; $x += 2) {
        $c = $src.GetPixel($x, $y)
        if ($c.R -gt 225 -and $c.G -gt 225 -and $c.B -gt 225 -and
            ([Math]::Abs($c.R - $c.G) -lt 12) -and ([Math]::Abs($c.G - $c.B) -lt 12)) {
            $colCount[$x]++; $rowCount[$y]++
        }
    }
}
$maxCol = ($colCount | Measure-Object -Maximum).Maximum
$maxRow = ($rowCount | Measure-Object -Maximum).Maximum
if ($maxCol -lt 30) { $src.Dispose(); throw '未检测到开始菜单面板' }
$colT = [int]($maxCol * 0.7); $rowT = [int]($maxRow * 0.7)
$minX = -1; $maxXi = -1; $minY = -1; $maxYi = -1
for ($x = 0; $x -lt $maxX; $x++) { if ($colCount[$x] -ge $colT) { if ($minX -lt 0) { $minX = $x }; $maxXi = $x } }
for ($y = 0; $y -lt $maxY; $y++) { if ($rowCount[$y] -ge $rowT) { if ($minY -lt 0) { $minY = $y }; $maxYi = $y } }
if ($minX -lt 0 -or $minY -lt 0) { $src.Dispose(); throw '未检测到开始菜单面板' }
# 直方图边沿会比面板实际边界宽几像素：向内收一点，确保不包含背景
$minX = $minX + 6 - $Pad; $minY = $minY + 4 - $Pad
$maxXi = $maxXi - 10 + $Pad; $maxYi = $maxYi - 4 + $Pad
$minX = [Math]::Max(0, $minX); $minY = [Math]::Max(0, $minY)
$maxXi = [Math]::Min($w - 1, $maxXi); $maxYi = [Math]::Min($h - 1, $maxYi)
$cw = $maxXi - $minX + 1; $ch = $maxYi - $minY + 1
if ($cw -lt 300 -or $ch -lt 300) { $src.Dispose(); throw '检测到的面板尺寸异常' }
$crop = $src.Clone((New-Object System.Drawing.Rectangle $minX, $minY, $cw, $ch), $src.PixelFormat)
$crop.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$src.Dispose(); $crop.Dispose()
Write-Output ("CROPPED {0} -> {1} ({2}x{3})" -f $In, $Out, $cw, $ch)
