# WaterAlarm v1.0.4 - Windows PowerShell 5.1, source-only portable application.
# MIT License. All WinForms controls are created on a DPI-aware STA thread.
param([switch]$CheckOnly)
# This script is intended to be launched by Main.vbs / Launcher.ps1.
$ErrorActionPreference = 'Stop'
$script:HomeDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:LogPath = Join-Path $script:HomeDir 'WaterAlarm.log'
$script:ConfigPath = Join-Path $script:HomeDir 'Config.json'
$script:Mutex = $null
$script:OwnsMutex = $false
$script:StopSignal = $null
$script:Context = $null
$script:Tray = $null
$script:TrayIcons = $null
$script:ClockTimer = $null
$script:StopTimer = $null
$script:CloseTimer = $null
$script:ActivityTimer = $null
$script:ActivityMonitor = $null
$script:ActivityState = 'Unknown'
$script:AutomaticPopup = $false
$script:Popup = $null
$script:Overlay = $null
$script:OverlayScreen = $null
$script:OverlayDpi = 0
$script:BigFont = $null
$script:SmallFont = $null
$script:Paused = $false
$script:Fired = New-Object 'System.Collections.Generic.HashSet[string]'

function Write-Log([string]$Level, [string]$Message) {
    try {
        $line = ('{0} [{1}] {2}{3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message, [Environment]::NewLine)
        [System.IO.File]::AppendAllText($script:LogPath, $line, [System.Text.Encoding]::UTF8)
    } catch { }
}

function Read-Config {
    if (-not (Test-Path -LiteralPath $script:ConfigPath -PathType Leaf)) {
        throw 'Config.json does not exist. Restore it from the distribution.'
    }
    $json = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8
    $c = $json | ConvertFrom-Json -ErrorAction Stop
    if ([int]$c.schemaVersion -ne 1) { throw 'Unsupported Config.json schemaVersion (expected 1).' }

    $times = @($c.times)
    if ($times.Count -lt 1 -or $times.Count -gt 48) { throw 'times must contain 1 to 48 entries.' }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($t in $times) {
        if ($t -isnot [string] -or $t -cnotmatch '^([01][0-9]|2[0-3]):[0-5][0-9]$') {
            throw "Invalid time '$t'. Use 24-hour HH:mm."
        }
        if (-not $seen.Add($t)) { throw "Duplicate reminder time: $t" }
    }
    if ([string]::IsNullOrWhiteSpace([string]$c.message) -or ([string]$c.message).Length -gt 80) {
        throw 'message must contain 1 to 80 characters.'
    }
    if ([string]::IsNullOrWhiteSpace([string]$c.hint) -or ([string]$c.hint).Length -gt 80) {
        throw 'hint must contain 1 to 80 characters.'
    }
    if ([int]$c.durationSeconds -lt 1 -or [int]$c.durationSeconds -gt 120) {
        throw 'durationSeconds must be 1 to 120.'
    }
    if ([int]$c.pollSeconds -lt 1 -or [int]$c.pollSeconds -gt 30) {
        throw 'pollSeconds must be 1 to 30.'
    }
    # Backward compatibility: existing customized v1 configs may omit this field.
    if ($null -eq $c.PSObject.Properties['idleMinutes']) {
        $c | Add-Member -NotePropertyName idleMinutes -NotePropertyValue 5
    }
    if (($c.idleMinutes -isnot [int] -and $c.idleMinutes -isnot [long]) -or
        $c.idleMinutes -lt 0 -or $c.idleMinutes -gt 1440) {
        throw 'idleMinutes must be an integer from 0 to 1440.'
    }
    if ($null -eq $c.appearance) { throw 'Missing appearance.' }
    if ([int]$c.appearance.width -lt 160 -or [int]$c.appearance.width -gt 1000 -or
        [int]$c.appearance.height -lt 60 -or [int]$c.appearance.height -gt 400) {
        throw 'appearance width/height are outside the allowed range.'
    }
    foreach ($property in @('background', 'foreground', 'hintColor')) {
        $color = [string]$c.appearance.$property
        if ($color -cnotmatch '^[0-9A-Fa-f]{6}$') {
            throw "appearance.$property must be exactly six hexadecimal digits."
        }
    }
    if ([string]::IsNullOrWhiteSpace([string]$c.appearance.font)) { throw 'Font name cannot be empty.' }
    if ([double]$c.appearance.mainFontPt -lt 8 -or [double]$c.appearance.mainFontPt -gt 50 -or
        [double]$c.appearance.hintFontPt -lt 6 -or [double]$c.appearance.hintFontPt -gt 20) {
        throw 'Font sizes are outside the allowed range.'
    }
    return $c
}

function Get-InstanceLock {
    # Local\ scopes the primitives to the interactive Windows session.
    $mutexName = 'Local\WaterAlarm.PS51.v1.Mutex'
    $eventName = 'Local\WaterAlarm.PS51.v1.Stop'
    $script:Mutex = [System.Threading.Mutex]::new($false, $mutexName)
    try {
        $script:OwnsMutex = $script:Mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $script:OwnsMutex = $true
    }
    if (-not $script:OwnsMutex) {
        # Equivalent intent to AHK #SingleInstance Force: ask the old worker to exit.
        for ($i = 0; $i -lt 12; $i++) {
            try {
                $existingSignal = [System.Threading.EventWaitHandle]::OpenExisting($eventName)
                try { [void]$existingSignal.Set() } finally { $existingSignal.Dispose() }
                break
            } catch [System.Threading.WaitHandleCannotBeOpenedException] {
                Start-Sleep -Milliseconds 100
            }
        }
        try {
            $script:OwnsMutex = $script:Mutex.WaitOne(8000)
        } catch [System.Threading.AbandonedMutexException] {
            $script:OwnsMutex = $true
        }
        if (-not $script:OwnsMutex) {
            Write-Log 'ERROR' 'Another instance refused to stop within 8 seconds; new instance exited.'
            return $false
        }
    }
    $script:StopSignal = [System.Threading.EventWaitHandle]::new(
        $false, [System.Threading.EventResetMode]::AutoReset, $eventName
    )
    return $true
}

function Set-DpiAwareness {
    # Deliberately compile Win32 interop before loading System.Windows.Forms.
    $native = @'
using System;
using System.Runtime.InteropServices;
public static class WaterAlarmNative {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint GetDpiForWindow(IntPtr hwnd);
}
'@
    Add-Type -TypeDefinition $native -ErrorAction Stop
    # -4 = DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 (Windows 10 1703+).
    $wanted = [IntPtr]::new(-4)
    $processOK = [WaterAlarmNative]::SetProcessDpiAwarenessContext($wanted)
    if (-not $processOK) {
        $errorCode = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        # The powershell.exe manifest may already have set the process default.
        Write-Log 'INFO' "Process DPI setting returned Win32 $errorCode; applying thread override."
    }
    $previous = [WaterAlarmNative]::SetThreadDpiAwarenessContext($wanted)
    if ($previous -eq [IntPtr]::Zero) {
        throw ('Could not enable Per-Monitor V2 DPI. Win32 error: ' +
               [System.Runtime.InteropServices.Marshal]::GetLastWin32Error())
    }
    Write-Log 'INFO' 'Per-Monitor V2 DPI context established before WinForms initialization.'
}

function Add-NonActivatingFormType {
    $source = @'
using System;
using System.Windows.Forms;
namespace WaterAlarm {
    public sealed class NoActivateForm : Form {
        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams {
            get {
                CreateParams p = base.CreateParams;
                p.ExStyle |= 0x08000080; // WS_EX_NOACTIVATE + WS_EX_TOOLWINDOW
                return p;
            }
        }
        protected override void WndProc(ref Message m) {
            if (m.Msg == 0x0021) { // WM_MOUSEACTIVATE
                m.Result = new IntPtr(3); // MA_NOACTIVATE, deliver the click
                return;
            }
            base.WndProc(ref m);
        }
    }
}
'@
    Add-Type -TypeDefinition $source -ReferencedAssemblies @('System.Windows.Forms.dll', 'System.Drawing.dll') -ErrorAction Stop
}

function Close-Reminder {
    $script:AutomaticPopup = $false
    if ($null -ne $script:CloseTimer) { $script:CloseTimer.Stop() }
    # Release the visual layer first, then the interactive center card. All
    # dismissal paths use this function; a cleanup error cannot strand the other.
    $overlay = $script:Overlay
    $script:Overlay = $null
    $script:OverlayScreen = $null
    $script:OverlayDpi = 0
    if ($null -ne $overlay) {
        try { $overlay.Dispose() } catch { Write-Log 'ERROR' ('Overlay cleanup: ' + $_.Exception.ToString()) }
    }
    $old = $script:Popup
    $script:Popup = $null
    if ($null -ne $old) {
        try { try { $old.Close() } finally { $old.Dispose() } }
        catch { Write-Log 'ERROR' ('Card cleanup: ' + $_.Exception.ToString()) }
    }
    if ($null -ne $script:BigFont) { $script:BigFont.Dispose(); $script:BigFont = $null }
    if ($null -ne $script:SmallFont) { $script:SmallFont.Dispose(); $script:SmallFont = $null }
}

function Show-Reminder {
    param([switch]$Automatic)
    Close-Reminder
    $script:AutomaticPopup = [bool]$Automatic
    try {
        $a = $script:Config.appearance
        $form = [WaterAlarm.NoActivateForm]::new()
        $script:Popup = $form
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
        $form.ShowInTaskbar = $false
        $form.TopMost = $true
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
        $form.BackColor = [System.Drawing.ColorTranslator]::FromHtml('#' + [string]$a.background)

        # Query the primary display in physical pixels after applying PMv2.
        $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $form.Location = [System.Drawing.Point]::new([int]$screen.Left, [int]$screen.Top)
        $dpi = [WaterAlarmNative]::GetDpiForWindow($form.Handle)
        if ($dpi -lt 96 -or $dpi -gt 768) { throw "Unexpected window DPI: $dpi" }
        $scale = [double]$dpi / 96.0
        $w = [int][Math]::Round([double]$a.width * $scale)
        $h = [int][Math]::Round([double]$a.height * $scale)
        $form.ClientSize = [System.Drawing.Size]::new($w, $h)

        # Form has no border; the frame and main label share the same geometric center.
        $left = [int]($screen.Left + [Math]::Floor(($screen.Width - $form.Width) / 2.0))
        $top = [int]($screen.Top + [Math]::Floor(($screen.Height - $form.Height) / 2.0))
        $form.Location = [System.Drawing.Point]::new($left, $top)
        $foreground = [System.Drawing.ColorTranslator]::FromHtml('#' + [string]$a.foreground)
        $background = $form.BackColor
        $overlayFill = $background
        $overlayOutline = $foreground
        $localCloseArea = [System.Drawing.Rectangle]::new(($left - $screen.Left), ($top - $screen.Top), $w, $h)
        try {
            $script:Overlay = [WaterAlarm.ReminderOverlay]::new($screen, $localCloseArea,
                [string]$script:Config.message, [string]$a.font, $overlayFill, $overlayOutline)
            $script:OverlayScreen = $screen
            $script:OverlayDpi = $dpi
        } catch {
            # An unsupported surface/font or a native composition failure must not
            # disable the reminder. Preserve the original card as a safe fallback.
            Write-Log 'WARN' ('Visual overlay failed; using original card: ' + $_.Exception.ToString())
            $script:Overlay = $null
        }

        $script:BigFont = [System.Drawing.Font]::new([string]$a.font, [single]$a.mainFontPt,
            [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Point)
        $script:SmallFont = [System.Drawing.Font]::new([string]$a.font, [single]$a.hintFontPt,
            [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Point)

        $main = [System.Windows.Forms.Label]::new()
        $main.Bounds = [System.Drawing.Rectangle]::new(0, 0, $w, $h)
        if ($null -ne $script:Overlay) {
            $main.Text = [string]$script:Config.hint
        } else {
            $main.Text = [string]$script:Config.message
        }
        $main.Font = $script:BigFont
        $main.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        $main.ForeColor = [System.Drawing.ColorTranslator]::FromHtml('#' + [string]$a.foreground)
        $main.BackColor = [System.Drawing.Color]::Transparent
        $form.Add_Click({ Close-Reminder })
        $main.Add_Click({ Close-Reminder })
        [void]$form.Controls.Add($main)

        if ($null -eq $script:Overlay) {
            $hint = [System.Windows.Forms.Label]::new()
            $hintY = [int][Math]::Round($h * 0.76)
            $hintH = [int][Math]::Round($h * 0.20)
            $hint.Bounds = [System.Drawing.Rectangle]::new(0, $hintY, $w, $hintH)
            $hint.Text = [string]$script:Config.hint
            $hint.Font = $script:SmallFont
            $hint.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
            $hint.ForeColor = [System.Drawing.ColorTranslator]::FromHtml('#' + [string]$a.hintColor)
            $hint.BackColor = [System.Drawing.Color]::Transparent
            $hint.Add_Click({ Close-Reminder })
            [void]$form.Controls.Add($hint)
            $hint.BringToFront()
        }

        $form.Show() # ShowWithoutActivation + WS_EX_NOACTIVATE keep keyboard focus.
        if ($null -ne $script:Overlay) {
            [WaterAlarm.ReminderOverlay]::RaiseCloseWindow($form.Handle)
        }
        $script:CloseTimer.Interval = [int]$script:Config.durationSeconds * 1000
        $script:CloseTimer.Start()
    } catch {
        Close-Reminder
        throw
    }
}


function Update-TrayStatus {
    if ($script:Paused) { $status = '已暂停' }
    else {
        $status = switch ($script:ActivityState) {
            'Active' { '正在运行' }
            'Idle' { '智能休眠' }
            'DesktopUnavailable' { '休眠（桌面不可用）' }
            'WaitingForInput' { '休眠（等待输入）' }
            default { '休眠（活动状态未知）' }
        }
    }
    $script:Tray.Text = '喝水提醒 - ' + $status
}

function Update-UserActivity {
    $state = [string]$script:ActivityMonitor.Poll()
    if ($state -ne $script:ActivityState) {
        $script:ActivityState = $state
        Write-Log 'INFO' ('User activity: ' + $state)
        Update-TrayStatus
    }
    # An automatic reminder must not survive into a blocked desktop or idle period.
    # Explicit preview is independent of the ordinary idle threshold and pause.
    if ($state -ne 'Active' -and $null -ne $script:Popup -and
        ($script:AutomaticPopup -or $state -eq 'DesktopUnavailable' -or $state -eq 'Unknown')) { Close-Reminder }
}

function Check-Clock {
    param([switch]$SuppressOnly)
    # Both the 1 s activity timer and the original schedule timer use this gate.
    # The activity timer can consume a suppressed slot but cannot show reminders.
    Update-UserActivity
    Invoke-ScheduledSlot -Now ([DateTime]::Now) -SuppressOnly:$SuppressOnly
}

function Invoke-ScheduledSlot {
    param([datetime]$Now, [switch]$SuppressOnly)
    if ($script:Paused) { return }
    $hhmm = $now.ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    if (-not $script:ReminderTimes.Contains($hhmm)) { return }
    if ($SuppressOnly -and $script:ActivityState -eq 'Active') { return }
    $key = $now.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    if ($script:Fired.Add($key)) {
        if ($script:ActivityState -ne 'Active') {
            Write-Log 'INFO' ("Skipped reminder: $key; activity: " + $script:ActivityState)
            return
        }
        Write-Log 'INFO' "Scheduled reminder: $key"
        Show-Reminder -Automatic
    }
}

function Set-PauseState {
    $script:Paused = -not $script:Paused
    if ($script:Paused) {
        $script:PauseItem.Text = '恢复提醒'
        $script:TrayIcons.SetPaused($true)
        Write-Log 'INFO' 'Reminders paused via tray menu.'
    } else {
        $script:PauseItem.Text = '暂停提醒'
        $script:TrayIcons.SetPaused($false)
        Write-Log 'INFO' 'Reminders resumed via tray menu.'
    }
    Update-UserActivity
    Update-TrayStatus
}

function Reload-TrayIcon {
    try {
        $result = $script:TrayIcons.Reload()
        Write-Log 'INFO' $result
    } catch {
        Write-Log 'WARN' ('Tray icon reload failed; keeping previous icon: ' + $_.Exception.Message)
    }
}

function Update-TrayIconDpi {
    try {
        $result = $script:TrayIcons.RefreshDpi()
        if ($result) { Write-Log 'INFO' $result }
    } catch {
        Write-Log 'WARN' ('Tray icon DPI refresh failed; keeping previous icon: ' + $_.Exception.Message)
    }
}

# Config-only diagnostics do not create GUI, timers or a persistent worker.
if ($CheckOnly) {
    try {
        $checked = Read-Config
        Write-Host 'Config.json: PASS' -ForegroundColor Green
        Write-Host ('Schedule: ' + ($checked.times -join ', '))
        Write-Host ('Duration: ' + $checked.durationSeconds + ' s; polling: ' + $checked.pollSeconds + ' s')
        Write-Host ('Idle threshold: ' + $checked.idleMinutes + ' min (0 = ordinary idle disabled)')
    } catch {
        Write-Host ('Config.json: FAIL - ' + $_.Exception.Message) -ForegroundColor Red
        exit 1
    }
    return
}

try {
    # Validate and initialize this replacement before asking a running copy to exit.
    $script:Config = Read-Config
    $script:ReminderTimes = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($t in $script:Config.times) { [void]$script:ReminderTimes.Add([string]$t) }
    Set-DpiAwareness

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    Add-NonActivatingFormType
    Add-Type -Path (Join-Path $script:HomeDir 'UserActivityMonitor.cs') -ErrorAction Stop
    $script:ActivityMonitor = [WaterAlarm.UserActivityMonitor]::new([int]$script:Config.idleMinutes)
    Add-Type -Path (Join-Path $script:HomeDir 'ReminderOverlay.cs') -ReferencedAssemblies @('System.Windows.Forms.dll', 'System.Drawing.dll') -ErrorAction Stop
    Add-Type -Path (Join-Path $script:HomeDir 'TrayIconManager.cs') -ReferencedAssemblies @('System.Windows.Forms.dll', 'System.Drawing.dll') -ErrorAction Stop
    [System.Windows.Forms.Application]::EnableVisualStyles()
    if (-not (Get-InstanceLock)) { return }

    $script:Context = [System.Windows.Forms.ApplicationContext]::new()
    $menu = [System.Windows.Forms.ContextMenuStrip]::new()
    $preview = [System.Windows.Forms.ToolStripMenuItem]::new('立即预览提醒')
    $script:PauseItem = [System.Windows.Forms.ToolStripMenuItem]::new('暂停提醒')
    $edit = [System.Windows.Forms.ToolStripMenuItem]::new('编辑配置（重启生效）')
    $reloadIcon = [System.Windows.Forms.ToolStripMenuItem]::new('重新加载图标')
    $openLog = [System.Windows.Forms.ToolStripMenuItem]::new('打开运行日志')
    $quit = [System.Windows.Forms.ToolStripMenuItem]::new('退出')
    [void]$menu.Items.Add($preview)
    [void]$menu.Items.Add($script:PauseItem)
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    [void]$menu.Items.Add($reloadIcon)
    [void]$menu.Items.Add($edit)
    [void]$menu.Items.Add($openLog)
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    [void]$menu.Items.Add($quit)

    $preview.Add_Click({ try { Show-Reminder } catch { Write-Log 'ERROR' ('Preview failed: ' + $_.Exception.ToString()) } })
    $script:PauseItem.Add_Click({ try { Set-PauseState } catch { Write-Log 'ERROR' ('Pause failed: ' + $_.Exception.ToString()) } })
    $reloadIcon.Add_Click({ Reload-TrayIcon })
    $edit.Add_Click({ try { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:ConfigPath + '"') } catch { Write-Log 'ERROR' ('Open config failed: ' + $_.Exception.ToString()) } })
    $openLog.Add_Click({ try { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:LogPath + '"') } catch { Write-Log 'ERROR' ('Open log failed: ' + $_.Exception.ToString()) } })
    $quit.Add_Click({ $script:Context.ExitThread() })

    $script:Tray = [System.Windows.Forms.NotifyIcon]::new()
    $script:TrayIcons = [PortableTray.TrayIconManager]::new(
        $script:Tray, $script:HomeDir, [System.Drawing.SystemIcons]::Information,
        [System.Drawing.SystemIcons]::Warning)
    Reload-TrayIcon
    Update-TrayStatus
    $script:Tray.ContextMenuStrip = $menu
    $script:Tray.Add_DoubleClick({ try { Show-Reminder } catch { Write-Log 'ERROR' ('Preview failed: ' + $_.Exception.ToString()) } })
    $script:Tray.Visible = $true

    $script:CloseTimer = [System.Windows.Forms.Timer]::new()
    $script:CloseTimer.Add_Tick({ try { Close-Reminder } catch { Write-Log 'ERROR' ('Close timer: ' + $_.Exception.ToString()) } })

    # Keep activity detection independent from the original configurable schedule.
    $script:ActivityTimer = [System.Windows.Forms.Timer]::new()
    $script:ActivityTimer.Interval = 1000
    $script:ActivityTimer.Add_Tick({
        try { Check-Clock -SuppressOnly } catch { Write-Log 'ERROR' ('Activity timer: ' + $_.Exception.ToString()) }
    })

    $script:ClockTimer = [System.Windows.Forms.Timer]::new()
    $script:ClockTimer.Interval = [int]$script:Config.pollSeconds * 1000
    $script:ClockTimer.Add_Tick({
        try { Check-Clock } catch { Write-Log 'ERROR' ('Clock timer: ' + $_.Exception.ToString()) }
        Update-TrayIconDpi
    })

    $script:StopTimer = [System.Windows.Forms.Timer]::new()
    $script:StopTimer.Interval = 250
    $script:StopTimer.Add_Tick({
        try {
            # On display reconfiguration dismiss the entire transient pair rather
            # than leave a stale full-screen surface or a misplaced close target.
            if ($null -ne $script:Overlay -and $null -ne $script:Popup) {
                $primary = [System.Windows.Forms.Screen]::PrimaryScreen
                if ($null -eq $primary -or -not $primary.Bounds.Equals($script:OverlayScreen) -or
                    [WaterAlarmNative]::GetDpiForWindow($script:Popup.Handle) -ne $script:OverlayDpi) {
                    Close-Reminder
                }
            }
            if ($script:StopSignal.WaitOne(0)) {
                Write-Log 'INFO' 'Restart requested by another instance.'
                $script:Context.ExitThread()
            }
        } catch { Write-Log 'ERROR' ('Stop event failed: ' + $_.Exception.ToString()) }
    })

    Write-Log 'INFO' ('WaterAlarm v1.0.4 started; schedule: ' + ($script:Config.times -join ', '))
    Update-UserActivity
    $script:ActivityTimer.Start()
    $script:ClockTimer.Start()
    $script:StopTimer.Start()
    # No immediate reminder on startup (same as the uploaded AHK file).
    [System.Windows.Forms.Application]::Run($script:Context)
}
catch {
    Write-Log 'ERROR' ('Fatal: ' + $_.Exception.ToString())
}
finally {
    try { Close-Reminder } catch { }
    foreach ($obj in @($script:ActivityTimer, $script:ClockTimer, $script:StopTimer, $script:CloseTimer)) {
        if ($null -ne $obj) { try { $obj.Stop(); $obj.Dispose() } catch { } }
    }
    if ($null -ne $script:Tray) {
        try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch { }
    }
    if ($null -ne $script:TrayIcons) { try { $script:TrayIcons.Dispose() } catch { } }
    if ($null -ne $script:Context) { try { $script:Context.Dispose() } catch { } }
    if ($null -ne $script:StopSignal) { try { $script:StopSignal.Dispose() } catch { } }
    if ($null -ne $script:Mutex) {
        if ($script:OwnsMutex) { try { $script:Mutex.ReleaseMutex() } catch { } }
        try { $script:Mutex.Dispose() } catch { }
    }
    Write-Log 'INFO' 'WaterAlarm worker exited.'
}
