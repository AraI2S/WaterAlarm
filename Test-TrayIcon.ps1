# Optional Windows-only self-test; fixtures exist only in a temporary directory.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -Path (Join-Path $PSScriptRoot 'TrayIconManager.cs') -ReferencedAssemblies @('System.Windows.Forms.dll', 'System.Drawing.dll')
function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) { throw $message }
    Write-Host ('PASS: ' + $message)
}
function New-TestPng([string]$path, [System.Drawing.Color]$color) {
    $bitmap = [System.Drawing.Bitmap]::new(64, 32, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try { $graphics.Clear($color) } finally { $graphics.Dispose() }
        $bitmap.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally { $bitmap.Dispose() }
}
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('WaterAlarm-icon-test-' + [Guid]::NewGuid().ToString('N'))
$tray = $null; $manager = $null
try {
    [void][System.IO.Directory]::CreateDirectory($root)
    $p = Join-Path $root 'Icon.png'
    $q = Join-Path $root 'Icon'
    $tray = [System.Windows.Forms.NotifyIcon]::new()
    $normal = [System.Drawing.SystemIcons]::Information
    $paused = [System.Drawing.SystemIcons]::Warning
    $manager = [PortableTray.TrayIconManager]::new($tray, $root, $normal, $paused)
    [void]$manager.Reload()
    Assert-True ([object]::ReferenceEquals($tray.Icon, $normal)) 'Missing icon: original default'
    New-TestPng $q ([System.Drawing.Color]::FromArgb(128, 30, 160, 70))
    [void]$manager.Reload()
    Assert-True $manager.HasCustomIcon 'Extensionless PNG loads'
    $old = $tray.Icon
    $manager.SetPaused($true)
    Assert-True ([object]::ReferenceEquals($tray.Icon, $old)) 'Pause retains custom icon'
    $manager.SetPaused($false)
    Assert-True ([object]::ReferenceEquals($tray.Icon, $old)) 'Resume retains custom icon'
    New-TestPng $p ([System.Drawing.Color]::FromArgb(128, 150, 30, 50))
    $status = $manager.Reload()
    Assert-True ($status -like '*Icon.png*') 'Icon.png takes precedence'
    $old = $tray.Icon
    $file = [System.IO.File]::Open($p, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $file.Dispose()
    Assert-True $true 'Loaded file can be opened exclusively'
    [System.IO.File]::WriteAllText($p, 'This is not a PNG.')
    $failed = $false
    try { [void]$manager.Reload() } catch { $failed = $true }
    Assert-True $failed 'Corrupt preferred file rejected (no silent lower-priority fallback)'
    Assert-True ([object]::ReferenceEquals($tray.Icon, $old)) 'Corrupt reload retains previous icon'
    Remove-Item -LiteralPath $p
    [void]$manager.Reload()
    Assert-True $manager.HasCustomIcon 'Removing preferred PNG switches to extensionless PNG on reload'
    # Inspect actual ICO data saved by System.Drawing.Icon. The 2:1 input must be centered
    # on a transparent square, and a half-alpha color must stay half-transparent.
    $pngBytes = [System.IO.File]::ReadAllBytes($q)
    foreach ($side in @(16,24,32,48)) {
        $icon = [PortableTray.TrayIconManager]::RenderIcon($pngBytes, [System.Drawing.Size]::new($side,$side))
        $ms = [System.IO.MemoryStream]::new()
        try {
            Assert-True ($icon.Width -eq $side -and $icon.Height -eq $side) "Native icon size ${side}x${side}"
            $icon.Save($ms)
            $b = $ms.ToArray()
            $offset = [BitConverter]::ToInt32($b,18)
            $head = [BitConverter]::ToInt32($b,$offset)
            Assert-True ($head -eq 40) '32-bit DIB header'
            $start = $offset + $head
            $center = $start + (($side / 2 * $side + $side / 2) * 4) + 3
            Assert-True ($b[$center] -ge 126 -and $b[$center] -le 130) 'Partial alpha retained'
            Assert-True ($b[$start+3] -eq 0) 'Transparent padding retained'
            $mask = $start + $side*$side*4
            Assert-True (($b[$mask] -band 128) -ne 0) 'Legacy mask marks transparent corner'
        } finally { $ms.Dispose(); $icon.Dispose() }
    }
    $manager.SetPaused($true)
    Remove-Item -LiteralPath $q
    [void]$manager.Reload()
    Assert-True (-not $manager.HasCustomIcon -and [object]::ReferenceEquals($tray.Icon, $paused)) 'Missing both: paused default restored'
    $manager.SetPaused($false)
    Assert-True ([object]::ReferenceEquals($tray.Icon, $normal)) 'Normal default restored on resume'
    Write-Host 'All icon self-tests passed.' -ForegroundColor Green
} finally {
    if ($null -ne $tray) { $tray.Dispose() }
    if ($null -ne $manager) { $manager.Dispose() }
    if ([System.IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}
