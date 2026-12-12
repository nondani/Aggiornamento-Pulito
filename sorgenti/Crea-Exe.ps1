# Crea "Aggiornamento Pulito.exe" a partire da AggiornamentoPulito.ps1.
# Usa solo il compilatore C# già incluso in Windows (.NET Framework 4).
# Da rilanciare ogni volta che si modifica lo script.

$ErrorActionPreference = 'Stop'
$src  = $PSScriptRoot
$root = Split-Path $src -Parent
$ico  = Join-Path $src 'icona.ico'
$out  = Join-Path $root 'Aggiornamento Pulito.exe'

# ---------------------------------------------------------------- icona
Add-Type -AssemblyName System.Drawing

function New-IconImage([int]$Size) {
    $bmp = New-Object Drawing.Bitmap $Size, $Size
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([Drawing.Color]::Transparent)
    $k = $Size / 256.0

    # sfondo: quadrato arrotondato blu
    $r = 56 * $k; $m = 8 * $k; $w = $Size - 2 * $m
    $path = New-Object Drawing.Drawing2D.GraphicsPath
    $path.AddArc($m, $m, 2 * $r, 2 * $r, 180, 90)
    $path.AddArc($m + $w - 2 * $r, $m, 2 * $r, 2 * $r, 270, 90)
    $path.AddArc($m + $w - 2 * $r, $m + $w - 2 * $r, 2 * $r, 2 * $r, 0, 90)
    $path.AddArc($m, $m + $w - 2 * $r, 2 * $r, 2 * $r, 90, 90)
    $path.CloseFigure()
    $grad = New-Object Drawing.Drawing2D.LinearGradientBrush (New-Object Drawing.PointF 0, 0), (New-Object Drawing.PointF $Size, $Size),
        ([Drawing.Color]::FromArgb(59, 130, 246)), ([Drawing.Color]::FromArgb(29, 78, 216))
    $g.FillPath($grad, $path)

    # due frecce circolari bianche (aggiornamento)
    $pen = New-Object Drawing.Pen ([Drawing.Color]::White), ([float](20 * $k))
    $pen.StartCap = 'Round'
    $pen.CustomEndCap = New-Object Drawing.Drawing2D.AdjustableArrowCap 2.2, 2.2, $true
    $c = 128 * $k; $rad = 72 * $k
    $rect = New-Object Drawing.RectangleF ($c - $rad), ($c - $rad), (2 * $rad), (2 * $rad)
    $g.DrawArc($pen, $rect, 200, 125)
    $g.DrawArc($pen, $rect, 20, 125)

    # scintilla centrale (pulizia)
    $s = 26 * $k; $t = 7 * $k
    $pts = @(
        (New-Object Drawing.PointF $c, ($c - $s)), (New-Object Drawing.PointF ($c + $t), ($c - $t)),
        (New-Object Drawing.PointF ($c + $s), $c), (New-Object Drawing.PointF ($c + $t), ($c + $t)),
        (New-Object Drawing.PointF $c, ($c + $s)), (New-Object Drawing.PointF ($c - $t), ($c + $t)),
        (New-Object Drawing.PointF ($c - $s), $c), (New-Object Drawing.PointF ($c - $t), ($c - $t))
    )
    $g.FillPolygon([Drawing.Brushes]::White, [Drawing.PointF[]]$pts)
    $g.Dispose()
    $bmp
}

$sizes = 256, 64, 48, 32, 16
$pngs = foreach ($sz in $sizes) {
    $b = New-IconImage $sz
    $ms = New-Object IO.MemoryStream
    $b.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
    $b.Dispose()
    , $ms.ToArray()
}
$fs = [IO.File]::Create($ico)
$bw = New-Object IO.BinaryWriter $fs
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $d = if ($sizes[$i] -ge 256) { 0 } else { $sizes[$i] }
    $bw.Write([byte]$d); $bw.Write([byte]$d); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32)
    $bw.Write([uint32]$pngs[$i].Length); $bw.Write([uint32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write([byte[]]$p) }
$bw.Close()
Write-Host "Icona creata: $ico"

# ---------------------------------------------------------------- compilazione
$csc = Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:windir 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
& $csc /nologo /target:winexe /optimize+ "/win32icon:$ico" `
    "/resource:$(Join-Path $root 'AggiornamentoPulito.ps1'),AggiornamentoPulito.ps1" `
    /reference:System.Windows.Forms.dll "/out:$out" (Join-Path $src 'Lanciatore.cs')
if ($LASTEXITCODE -ne 0) { throw "Compilazione non riuscita (codice $LASTEXITCODE)" }
Write-Host "Creato: $out"
