# 🤖 Generate placeholder MSIX tile/logo assets for the Eleven Windows app.
#
# The packaged (MSIX) build validates the logo PNGs referenced in
# Package.appxmanifest. Visual Studio's WinUI template ships defaults; if you
# cloned this repo (which doesn't commit binaries) you need to create them. This
# script draws simple branded placeholders — swap in real artwork before shipping.
#
#   pwsh windows/tools/gen-assets.ps1        # or Windows PowerShell 5.1
#
# Run from the repo root (or anywhere — paths are resolved relative to this file).

Add-Type -AssemblyName System.Drawing

$assets = Join-Path $PSScriptRoot "..\Eleven\Assets"
New-Item -ItemType Directory -Force -Path $assets | Out-Null

# name -> [width, height]
$sizes = @{
    "StoreLogo.png"          = @(50, 50)
    "Square44x44Logo.png"    = @(44, 44)
    "Square150x150Logo.png"  = @(150, 150)
    "Wide310x150Logo.png"    = @(310, 150)
    "SmallTile.png"          = @(71, 71)
    "LargeTile.png"          = @(310, 310)
    "SplashScreen.png"       = @(620, 300)
}

$bg = [System.Drawing.Color]::FromArgb(255, 88, 101, 242) # a friendly indigo

foreach ($name in $sizes.Keys) {
    $w = $sizes[$name][0]; $h = $sizes[$name][1]
    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = "AntiAlias"
    $g.Clear($bg)
    $g.TextRenderingHint = "AntiAliasGridFit"
    $fontSize = [Math]::Max(8, [Math]::Min($w, $h) * 0.5)
    $font = New-Object System.Drawing.Font("Segoe UI", $fontSize, [System.Drawing.FontStyle]::Bold)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = "Center"; $fmt.LineAlignment = "Center"
    $rect = New-Object System.Drawing.RectangleF(0, 0, $w, $h)
    $g.DrawString("E", $font, [System.Drawing.Brushes]::White, $rect, $fmt)
    $g.Dispose()
    $out = Join-Path $assets $name
    $bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Host "wrote $out ($w x $h)"
}

Write-Host "Done. Replace these with real artwork before publishing."
