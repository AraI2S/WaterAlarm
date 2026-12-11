# Windows PowerShell 5.1. Pure bitmap checks; does not create visible windows.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -Path (Join-Path $root 'ReminderOverlay.cs') -ReferencedAssemblies @('System.Windows.Forms.dll','System.Drawing.dll')
$outline = [System.Drawing.ColorTranslator]::FromHtml('#2F5D3A')
$fill = [System.Drawing.ColorTranslator]::FromHtml('#E7F3E8')
function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}
$cases = @(
    @{W=1920;H=1080;CW=400;CH=100;Text='起来喝水';Four=$true},
    @{W=3840;H=2160;CW=800;CH=200;Text='起来喝水';Four=$true},
    @{W=1080;H=1920;CW=400;CH=100;Text='起来喝水';Four=$true},
    @{W=3440;H=1440;CW=600;CH=150;Text='起来喝水';Four=$true},
    @{W=1280;H=720;CW=400;CH=100;Text='起来喝杯水';Four=$false}
)
try {
    for ($i=0; $i -lt $cases.Count; $i++) {
        $c=$cases[$i]
        Write-Progress -Activity 'Reminder overlay bitmap checks' -Status ('{0}/{1}: {2}x{3}' -f ($i+1),$cases.Count,$c.W,$c.H) -PercentComplete (100*$i/$cases.Count)
        $x=[int][Math]::Floor(($c.W-$c.CW)/2.0); $y=[int][Math]::Floor(($c.H-$c.CH)/2.0)
        $area=[System.Drawing.Rectangle]::new($x,$y,[int]$c.CW,[int]$c.CH)
        $bmp=[WaterAlarm.ReminderOverlay]::Render([System.Drawing.Size]::new($c.W,$c.H),$area,$c.Text,'Microsoft YaHei UI',$fill,$outline)
        try {
            Assert ($bmp.PixelFormat -eq [System.Drawing.Imaging.PixelFormat]::Format32bppPArgb) 'Expected premultiplied alpha surface.'
            $hits=@(0,0,0,0); $transparent=0; $partial=0
            # Sample the full image. Verify each default glyph quadrant and the blank central band.
            for ($py=0; $py -lt $c.H; $py+=16) {
                for ($px=0; $px -lt $c.W; $px+=16) {
                    $alpha=$bmp.GetPixel($px,$py).A
                    if ($py -ge $area.Top -and $py -lt $area.Bottom) {
                        Assert ($alpha -eq 0) 'Visible pixels entered the reserved center band.'
                    }
                    if ($alpha -eq 0) { $transparent++ }
                    else {
                        if ($alpha -lt 255) { $partial++ }
                        $q=0; if ($px -ge $c.W/2) { $q+=1 }; if ($py -ge $c.H/2) { $q+=2 }
                        $hits[$q]++
                    }
                }
            }
            Assert ($transparent -gt 0 -and $partial -gt 0) 'Missing transparent or translucent pixels.'
            if ($c.Four) { foreach ($count in $hits) { Assert ($count -gt 10) 'Missing visible ink in a quadrant.' } }
            else { Assert (($hits[0]+$hits[1] -gt 0) -and ($hits[2]+$hits[3] -gt 0)) 'Missing custom message line.' }
            Write-Host ('PASS {0}x{1}; center transparent; quadrant samples: {2}' -f $c.W,$c.H,($hits -join ', ')) -ForegroundColor Green
        } finally { $bmp.Dispose() }
    }
    $rejected=$false
    try { $bad=[WaterAlarm.ReminderOverlay]::Render([System.Drawing.Size]::new(640,480),[System.Drawing.Rectangle]::new(0,0,640,480),'起来喝水','Microsoft YaHei UI',$fill,$outline); $bad.Dispose() }
    catch { $rejected=$true }
    Assert $rejected 'Invalid layout was not rejected.'
    Write-Host 'Reminder overlay bitmap checks: PASS' -ForegroundColor Green
} finally { Write-Progress -Activity 'Reminder overlay bitmap checks' -Completed }
