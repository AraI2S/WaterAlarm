# Windows PowerShell 5.1. Deterministic state/actual schedule policy checks.
# No UI, no background worker, no real input, no change to config or log.
param([switch]$Live)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Add-Type -Path (Join-Path $root 'UserActivityMonitor.cs') -ErrorAction Stop
function Expect([string]$Actual, [string]$Expected, [string]$Case) {
    if ($Actual -cne $Expected) { throw "$Case : expected $Expected, got $Actual" }
    Write-Host "PASS $Case" -ForegroundColor Green
}
function Gate([int]$Minutes) { return [WaterAlarm.ActivityGate]::new($Minutes) }
$g = Gate 5
Expect ($g.Observe(100000,100000,99000)) Active 'Active startup'
Expect ($g.Observe(398999,398999,99000)) Active 'Before idle boundary'
Expect ($g.Observe(399000,399000,99000)) Idle 'Exactly 5 min idle'
Expect ($g.Observe(400000,400000,399900)) Active 'New input restores ordinary idle'
Expect ($g.Observe(401000,401000,399000)) Active 'Older timestamp not accepted'
Expect ($g.Observe(699900,699900,399000)) Idle 'Older timestamp does not extend activity'
$g = Gate 5
Expect ($g.Observe(500000,500000,100000)) Idle 'Idle at startup'
$g = Gate 5
Expect ($g.Observe(4294967200,4294967200,4294967100)) Active 'Before DWORD wrap'
Expect ($g.Observe(4294967396,4294967396,100)) Active 'Input after DWORD wrap'
Expect ($g.Observe(4295267396,4295267396,100)) Idle 'Idle after wrap'
Expect ($g.Observe(8589934692,8589934692,100)) Idle 'Unchanged input over full wrap remains idle'
Expect ($g.Observe(8589935000,8589935000,408)) Active 'New input after long uptime'
$g = Gate 5
Expect ($g.Observe(400000,400000,399900)) Active 'Before suspend'
Expect ($g.Observe(1000000,401000,399900)) WaitingForInput 'Automatic wake does not resume'
Expect ($g.Observe(1000500,401500,399900)) WaitingForInput 'No new input after wake'
Expect ($g.Observe(1001000,402000,1000800)) Active 'New input after wake'
Expect ($g.Block([WaterAlarm.ActivityState]::DesktopUnavailable)) DesktopUnavailable 'Locked desktop'
Expect ($g.Observe(1003000,404000,1002900)) WaitingForInput 'Unlock input alone does not resume'
Expect ($g.Observe(1004000,405000,1002900)) WaitingForInput 'Wait for fresh desktop input'
Expect ($g.Observe(1005000,406000,1004900)) Active 'Desktop input resumes'
Expect ($g.Block([WaterAlarm.ActivityState]::Unknown)) Unknown 'API failure'
Expect ($g.Observe(1006000,407000,1004900)) WaitingForInput 'Recovery conservatively waits'
Expect ($g.Observe(1007000,408000,1006900)) Active 'Recovery after input'
$g = Gate 0
Expect ($g.Observe(600000,600000,100)) Active '0 disables ordinary idle only'
Expect ($g.Block([WaterAlarm.ActivityState]::DesktopUnavailable)) DesktopUnavailable '0 still guards locked desktop'
Expect ($g.Observe(601000,601000,600900)) WaitingForInput '0 still waits after lock'
Expect ($g.Observe(602000,602000,601900)) Active '0 resumes on input'
$g = Gate 5
Expect ($g.Observe(1000,1000,1100)) Unknown 'Invalid future timestamp at early uptime'
Expect ($g.Observe(2000,2000,1900)) WaitingForInput 'Invalid sample recovery baseline'
Expect ($g.Observe(3000,3000,2900)) Active 'Valid new event after invalid sample'

# Parse actual production script, import only the pure schedule function.
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'WaterAlarm.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw ($errors | Out-String) }
$node = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ScheduledSlot' }, $true)
if ($null -eq $node) { throw 'Schedule function not found.' }
. ([scriptblock]::Create($node.Extent.Text))
$script:ReminderTimes = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($t in @('10:20','11:10','14:30')) { [void]$script:ReminderTimes.Add($t) }
$script:Fired = New-Object 'System.Collections.Generic.HashSet[string]'
$script:Paused = $false
$script:Shown = 0
$script:Skipped = 0
function Show-Reminder { param([switch]$Automatic) if (-not $Automatic) { throw 'Expected automatic reminder' }; $script:Shown++ }
function Write-Log([string]$Level,[string]$Message) { if ($Message.StartsWith('Skipped reminder:')) { $script:Skipped++ } }
$base = [datetime]::new(2026,12,11,10,20,0)
$script:ActivityState = 'Idle'
Invoke-ScheduledSlot -Now $base -SuppressOnly
Expect $script:Skipped 1 'Sleeping slot consumed'
$script:ActivityState = 'Active'
Invoke-ScheduledSlot -Now ($base.AddSeconds(20))
Expect $script:Shown 0 'No same-minute catch-up'
Invoke-ScheduledSlot -Now ($base.AddMinutes(20))
Expect $script:Shown 0 'No out-of-slot catch-up'
Invoke-ScheduledSlot -Now ($base.AddMinutes(50)) -SuppressOnly
Expect $script:Shown 0 'Activity poll does not display'
Invoke-ScheduledSlot -Now ($base.AddMinutes(50))
Invoke-ScheduledSlot -Now ($base.AddMinutes(50).AddSeconds(15))
Expect $script:Shown 1 'Next scheduled slot exactly once'
$script:Paused = $true
Invoke-ScheduledSlot -Now ($base.AddHours(4).AddMinutes(10))
Expect $script:Shown 1 'Manual pause remains independent'
$script:Paused = $false
$script:ActivityState = 'Unknown'
Invoke-ScheduledSlot -Now ($base.AddHours(4).AddMinutes(10))
Expect $script:Skipped 2 'Unknown state suppresses reminder'
$script:ActivityState = 'Active'
Invoke-ScheduledSlot -Now ($base.AddDays(1))
Expect $script:Shown 2 'Next day can fire normally'
Write-Host 'UserActivity and schedule checks: PASS' -ForegroundColor Green

if ($Live) {
    $monitor = [WaterAlarm.UserActivityMonitor]::new(5)
    Write-Host ('Live session activity (5 min): ' + $monitor.Poll())
}
