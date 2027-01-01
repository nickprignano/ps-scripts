#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    WinPulse: a small background watcher that notices known Windows health problems and tells you.

.DESCRIPTION
    WinPulse samples CPU load, speed and temperature, memory, power and per-app memory every
    -IntervalSeconds (30 by default), checks the samples against signatures, and shows a Windows
    notification with the cause and the fix when one matches. It never changes anything.

    Signatures are .psd1 data files in the signatures folder next to this script. To tune one
    without touching the repo, copy it to %LOCALAPPDATA%\WinPulse\signatures and edit the copy:
    a file there with the same Id wins. Set Enabled = $false in a copy to turn one off.

    It runs as you, unelevated, so its notifications reach your desktop. Everything it reads is
    readable by a normal user. It is not out of band: if Windows freezes, WinPulse freezes too.
    Its sample log shows what led up to it, and after an unexpected restart it tells you so, with
    its last readings from before.

    Files, all in %LOCALAPPDATA%\WinPulse:
      samples-YYYYMMDD.csv  one line per sample, kept -RetainDays days
      alerts.jsonl          every alert raised
      watcher.log           starts, stops, errors, signature problems
      heartbeat.json        last time the watcher was alive, its own CPU use
      state.json            when each alert last fired, so a restart respects cooldowns

    Modes:
      (none)       watch until stopped. This is what the scheduled task runs.
      -Once        take one sample now and show which signatures match. Good first test.
      -Status      is it installed and running, its own CPU use, recent alerts.
      -TestAlert   show a sample notification.
      -Install     copy to %LOCALAPPDATA%\Programs\WinPulse and register a scheduled task that
                   starts it at sign-in and checks every 5 minutes that it is still running.
                   Run this from a normal, not elevated, PowerShell window.
      -Uninstall   stop it and remove the task and program copy. Logs are kept.

.PARAMETER IntervalSeconds
    Seconds between samples. Per-app memory and the event log are read every 4th sample.
.PARAMETER RetainDays
    Days of sample logs to keep.
.PARAMETER DataDir
    Where logs and state go. Default: %LOCALAPPDATA%\WinPulse.
.PARAMETER NoNotify
    Log alerts but don't show notifications.
.PARAMETER KitPath
    Path to ScriptKit.psd1. Default: the installed copy, else the copy in this repo.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -Once
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -Install
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Read inside the script''s functions, which the rule does not follow.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseCompatibleTypes', '', Justification = 'Only the PowerShell 7 fallback uses it, after Add-Type System.Windows.Forms.')]
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Watch')]
param(
    [Parameter(ParameterSetName = 'Once')][switch] $Once,
    [Parameter(ParameterSetName = 'Status')][switch] $Status,
    [Parameter(ParameterSetName = 'TestAlert')][switch] $TestAlert,
    [Parameter(ParameterSetName = 'Install')][switch] $Install,
    [Parameter(ParameterSetName = 'Uninstall')][switch] $Uninstall,
    [ValidateRange(5, 600)][int] $IntervalSeconds = 30,
    [ValidateRange(1, 365)][int] $RetainDays = 14,
    [string] $DataDir,
    [switch] $NoNotify,
    [string] $KitPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ScriptVersion = '0.1.0'
$TaskName = 'WinPulse'
$SlowEvery = 4          # per-app memory and event counts every Nth sample
$MinTrackMB = 50        # apps smaller than this are not tracked for leaks

# $PSScriptRoot is empty in param defaults under Windows PowerShell 5.1 -File (L-012), so resolve here.
$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Path $MyInvocation.MyCommand.Path -Parent }
if (-not $KitPath) {
    foreach ($candidate in @(
            (Join-Path (Join-Path $scriptDir 'ScriptKit') 'ScriptKit.psd1'),
            (Join-Path (Join-Path (Join-Path (Split-Path (Split-Path $scriptDir -Parent) -Parent) 'kit') 'ScriptKit') 'ScriptKit.psd1'))) {
        if (Test-Path -LiteralPath $candidate) { $KitPath = $candidate; break }
    }
}
if ($KitPath) { Import-Module $KitPath -Force } else { Import-Module ScriptKit }
Import-Module (Join-Path $scriptDir 'WinPulse.psm1') -Force

$onWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
if (-not $onWindows) { throw 'WinPulse watches Windows. The engine module (WinPulse.psm1) runs anywhere for tests.' }

if (-not $DataDir) { $DataDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'WinPulse' }
$SignatureDirs = @((Join-Path $scriptDir 'signatures'), (Join-Path $DataDir 'signatures'))
$ProgramDir = Join-Path (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs') 'WinPulse'

#region Files ---------------------------------------------------------------------------------------

function Write-PulseLog([string] $Text) {
    $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Text
    try { Write-KitUtf8File -Path (Join-Path $DataDir 'watcher.log') -Value $line -Append -WhatIf:$false } catch { Write-Verbose $_.Exception.Message }
}

function Read-PulseJson([string] $Name) {
    $p = Join-Path $DataDir $Name
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null }
}

function Save-PulseJson([string] $Name, $Object) {
    Write-KitUtf8File -Path (Join-Path $DataDir $Name) -Value ($Object | ConvertTo-Json -Depth 5) -WhatIf:$false
}

function Read-PulseLastAlert {
    $map = @{}
    $saved = Read-PulseJson 'state.json'
    if ($saved -and $saved.PSObject.Properties['LastAlert'] -and $saved.LastAlert) {
        foreach ($p in $saved.LastAlert.PSObject.Properties) { $map[$p.Name] = $p.Value }
    }
    return $map
}

function Limit-PulseLog {
    $cutoff = (Get-Date).Date.AddDays(-$RetainDays)
    foreach ($f in @(Get-ChildItem -LiteralPath $DataDir -Filter 'samples-*.csv' -File -ErrorAction SilentlyContinue)) {
        if ($f.LastWriteTime -lt $cutoff) { Remove-Item -LiteralPath $f.FullName -Force -WhatIf:$false }
    }
}

$CsvColumns = 'time,cpuUtil,cpuPerf,tempC,availMB,commitPct,onBattery,batteryPct,selfCpuPct,topMemory,topCpu'

function Write-PulseSampleLog([datetime] $Time, [hashtable] $M, [string] $TopMem, [string] $TopCpu) {
    $p = Join-Path $DataDir ('samples-{0}.csv' -f $Time.ToString('yyyyMMdd'))
    if (-not (Test-Path -LiteralPath $p)) { Write-KitUtf8File -Path $p -Value $CsvColumns -WhatIf:$false }
    $fields = @($Time.ToString('s'))
    foreach ($k in 'cpu.util', 'cpu.perf', 'temp.c', 'mem.availMB', 'mem.commitPct', 'power.onBattery', 'power.batteryPct', 'self.cpuPct') {
        $fields += $(if ($M.ContainsKey($k) -and $null -ne $M[$k]) { [math]::Round([double]$M[$k], 1).ToString([Globalization.CultureInfo]::InvariantCulture) } else { '' })
    }
    $fields += ('"{0}"' -f $TopMem.Replace('"', "'"))
    $fields += ('"{0}"' -f $TopCpu.Replace('"', "'"))
    Write-KitUtf8File -Path $p -Value ($fields -join ',') -Append -WhatIf:$false
}

#endregion

#region Sampling ------------------------------------------------------------------------------------

function Open-PulseCounter([string] $Category, [string] $Counter, [string] $Instance) {
    try {
        $c = if ($Instance) { New-Object System.Diagnostics.PerformanceCounter($Category, $Counter, $Instance, $true) }
        else { New-Object System.Diagnostics.PerformanceCounter($Category, $Counter, $true) }
        $null = $c.NextValue()   # the first read of a rate counter is always 0
        return $c
    }
    catch { Write-PulseLog "Counter '$Category\$Counter' not available: $($_.Exception.Message)"; return $null }
}

function Initialize-PulseSampler {
    # Counters are opened once and read with NextValue(): far cheaper than Get-Counter each time.
    $s = @{
        Counters = [ordered]@{
            'cpu.util'      = Open-PulseCounter 'Processor Information' '% Processor Utility' '_Total'
            'cpu.perf'      = Open-PulseCounter 'Processor Information' '% Processor Performance' '_Total'
            'mem.availMB'   = Open-PulseCounter 'Memory' 'Available MBytes' ''
            'mem.commitPct' = Open-PulseCounter 'Memory' '% Committed Bytes In Use' ''
        }
        Thermal  = New-Object System.Collections.Generic.List[object]
        Cores    = [Environment]::ProcessorCount
        PrevCpu  = @{}
        PrevTime = Get-Date
        Self     = [Diagnostics.Process]::GetCurrentProcess()
        SelfPrev = [Diagnostics.Process]::GetCurrentProcess().TotalProcessorTime
        SelfTime = Get-Date
        TopMem   = ''
        TopCpu   = ''
        LogReadable = @{}
    }
    try {
        $cat = New-Object System.Diagnostics.PerformanceCounterCategory('Thermal Zone Information')
        foreach ($inst in @($cat.GetInstanceNames())) {
            $t = Open-PulseCounter 'Thermal Zone Information' 'Temperature' $inst
            if ($t) { $s.Thermal.Add($t) }
        }
    }
    catch { Write-PulseLog "No ACPI thermal zones: $($_.Exception.Message)" }
    try {
        if (-not ('WinPulse.Power' -as [type])) {
            Add-Type -Namespace WinPulse -Name Power -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
public struct Status { public byte ACLineStatus; public byte BatteryFlag; public byte BatteryLifePercent; public byte SystemStatusFlag; public int BatteryLifeTime; public int BatteryFullLifeTime; }
[DllImport("kernel32.dll")] public static extern bool GetSystemPowerStatus(out Status status);
'@
        }
        $s['Power'] = $true
    }
    catch { $s['Power'] = $false; Write-PulseLog "Power status not available: $($_.Exception.Message)" }
    return $s
}

function Get-PulseEventCount([hashtable] $Sampler, [hashtable] $Filter, [timespan] $Window) {
    $log = [string]$Filter.LogName
    if (-not $Sampler.LogReadable.ContainsKey($log)) {
        # L-013: an unreadable log reports "no events", so prove it is readable first.
        try { $null = Get-WinEvent -ListLog $log -ErrorAction Stop; $Sampler.LogReadable[$log] = $true }
        catch { $Sampler.LogReadable[$log] = $false; Write-PulseLog "Event log '$log' is not readable as this user; its signatures are skipped." }
    }
    if (-not $Sampler.LogReadable[$log]) { return $null }
    $f = @{}
    foreach ($k in $Filter.Keys) { $f[$k] = $Filter[$k] }
    $f['StartTime'] = (Get-Date) - $Window
    try { return @(Get-WinEvent -FilterHashtable $f -MaxEvents 1000 -ErrorAction Stop).Count }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return 0 }
        Write-PulseLog "Event query on '$log' failed: $($_.Exception.Message)"
        return $null
    }
}

function Get-PulseSample([hashtable] $Sampler, [switch] $Slow, [object[]] $EventQuery) {
    $m = @{}
    foreach ($k in $Sampler.Counters.Keys) {
        $c = $Sampler.Counters[$k]
        if ($c) { try { $m[$k] = [double]$c.NextValue() } catch { $m[$k] = $null } }
    }
    $temps = @(foreach ($t in $Sampler.Thermal) { try { $v = [double]$t.NextValue(); if ($v -gt 200) { $v - 273.15 } } catch { Write-Verbose 'thermal read failed' } })
    if ($temps.Count) { $m['temp.c'] = [math]::Round(($temps | Measure-Object -Maximum).Maximum, 1) }
    if ($Sampler.Power) {
        $ps = New-Object 'WinPulse.Power+Status'
        if (([type]'WinPulse.Power')::GetSystemPowerStatus([ref]$ps)) {
            # ACLineStatus: 0 offline, 1 online, 255 unknown. BatteryLifePercent 255 means no battery.
            if ($ps.ACLineStatus -ne 255) { $m['power.onBattery'] = $(if ($ps.ACLineStatus -eq 0) { 1 } else { 0 }) }
            if ($ps.BatteryLifePercent -ne 255) { $m['power.batteryPct'] = [int]$ps.BatteryLifePercent }
        }
    }

    $now = Get-Date
    $self = $Sampler.Self
    $self.Refresh()
    $selfCpu = $self.TotalProcessorTime
    $secs = [math]::Max(0.001, ($now - $Sampler.SelfTime).TotalSeconds)
    $m['self.cpuPct'] = 100 * ($selfCpu - $Sampler.SelfPrev).TotalSeconds / ($secs * $Sampler.Cores)
    $Sampler.SelfPrev = $selfCpu; $Sampler.SelfTime = $now

    if ($Slow) {
        $mem = @{}; $cpuNow = @{}; $cpuByName = @{}
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
            $mem[$p.ProcessName] = [double]$mem[$p.ProcessName] + [double]$p.PrivateMemorySize64
            if ($null -ne $p.CPU) { $cpuNow[$p.Id] = @($p.ProcessName, [double]$p.CPU) }
        }
        $span = [math]::Max(1, ($now - $Sampler.PrevTime).TotalSeconds)
        foreach ($id in $cpuNow.Keys) {
            if (-not $Sampler.PrevCpu.ContainsKey($id)) { continue }
            $d = $cpuNow[$id][1] - $Sampler.PrevCpu[$id][1]
            if ($d -gt 0) { $cpuByName[$cpuNow[$id][0]] = [double]$cpuByName[$cpuNow[$id][0]] + 100 * $d / ($span * $Sampler.Cores) }
        }
        $Sampler.PrevCpu = $cpuNow; $Sampler.PrevTime = $now
        foreach ($n in $mem.Keys) {
            $mb = $mem[$n] / 1MB
            if ($mb -ge $MinTrackMB) { $m[('proc.{0}.privMB' -f $n)] = [math]::Round($mb, 1) }
        }
        $Sampler.TopMem = (@($mem.Keys | Sort-Object { $mem[$_] } -Descending | Select-Object -First 3 |
                ForEach-Object { '{0}:{1:N0}MB' -f $_, ($mem[$_] / 1MB) }) -join ' ')
        $Sampler.TopCpu = (@($cpuByName.Keys | Sort-Object { $cpuByName[$_] } -Descending | Select-Object -First 3 |
                ForEach-Object { '{0}:{1:N0}%' -f $_, $cpuByName[$_] }) -join ' ')
        foreach ($q in @($EventQuery)) {
            if ($null -eq $q) { continue }
            $n = Get-PulseEventCount -Sampler $Sampler -Filter $q.Filter -Window $q.Window
            if ($null -ne $n) { $m[$q.Key] = $n }
        }
    }
    return $m
}

#endregion

#region Notifications -------------------------------------------------------------------------------

$script:NotifyIcon = $null

function Show-PulseNotification {
    [CmdletBinding()]
    param($Alert)
    if ($NoNotify) { return }
    $title = [string]$Alert.Title
    $body = [string]$Alert.Message
    if ($Alert.Fix) { $body += "`n" + [string]$Alert.Fix }
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        # Windows PowerShell 5.1 can reach WinRT toasts directly. They show as "Windows PowerShell".
        try {
            $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
            $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
            $esc = { param($t) [Security.SecurityElement]::Escape([string]$t) }
            $xml = '<toast duration="long"><visual><binding template="ToastGeneric"><text>{0}</text><text>{1}</text><text>{2}</text></binding></visual></toast>' -f
            (& $esc $title), (& $esc $Alert.Message), (& $esc $Alert.Fix)
            $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
            $doc.LoadXml($xml)
            $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
            [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($doc))
            return
        }
        catch { Write-PulseLog "Toast failed, using a tray balloon: $($_.Exception.Message)" }
    }
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        if (-not $script:NotifyIcon) {
            $script:NotifyIcon = New-Object -TypeName 'System.Windows.Forms.NotifyIcon'
            $script:NotifyIcon.Icon = ([type]'System.Drawing.SystemIcons')::Information
            $script:NotifyIcon.Text = 'WinPulse'
        }
        $script:NotifyIcon.Visible = $true
        $icon = if ($Alert.Severity -eq 'Problem') { 'Error' } elseif ($Alert.Severity -eq 'Warn') { 'Warning' } else { 'Info' }
        $script:NotifyIcon.ShowBalloonTip(30000, $title, $body, $icon)
    }
    catch { Write-PulseLog "Notification failed: $($_.Exception.Message)" }
}

function Send-PulseAlert($Alert) {
    Write-KitUtf8File -Path (Join-Path $DataDir 'alerts.jsonl') -Value ($Alert | ConvertTo-Json -Compress -Depth 4) -Append -WhatIf:$false
    Write-PulseLog ('ALERT {0}: {1}' -f $Alert.Key, $Alert.Message)
    Show-PulseNotification $Alert
}

#endregion

#region Unexpected restart --------------------------------------------------------------------------

function Get-PulseLastSampleLine([datetime] $Before) {
    $files = @(Get-ChildItem -LiteralPath $DataDir -Filter 'samples-*.csv' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 2)
    foreach ($f in $files) {
        $rows = @(Import-Csv -LiteralPath $f.FullName | Where-Object { $_.time -and [datetime]$_.time -le $Before })
        if ($rows.Count) { return $rows[-1] }
    }
    return $null
}

function Test-PulseUnexpectedRestart {
    # Kernel-Power 41: Windows restarted without shutting down cleanly (crash, freeze and hard
    # power-off, or power loss). Report it once, with WinPulse's last readings from before it.
    $hb = Read-PulseJson 'heartbeat.json'
    if (-not $hb -or -not $hb.PSObject.Properties['lastSeen']) { return }
    $lastSeen = ConvertFrom-PulseStateTime $hb.lastSeen
    try { $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $lastSeen } -MaxEvents 1 -ErrorAction Stop) }
    catch { return }
    if ($ev.Count -eq 0) { return }
    $row = Get-PulseLastSampleLine -Before $ev[0].TimeCreated
    $before = if ($row) {
        ' Last readings ({0}): CPU {1}% busy at {2}% speed, {3} C, {4:N1} GB memory free, top memory {5}.' -f
        ([datetime]$row.time).ToString('HH:mm'), $row.cpuUtil, $row.cpuPerf, $row.tempC, ([double]$row.availMB / 1024), $row.topMemory
    }
    else { '' }
    Send-PulseAlert ([pscustomobject]@{
            Time = (Get-Date).ToString('o'); Id = 'winpulse.unexpected-restart'; Key = 'winpulse.unexpected-restart'; App = $null
            Severity = 'Warn'; Title = 'Windows restarted unexpectedly'
            Message = ('Windows did not shut down cleanly at {0:yyyy-MM-dd HH:mm}.{1}' -f $ev[0].TimeCreated, $before)
            Fix = 'Check Reliability Monitor (perfmon /rel) for that time, then run WinHealth.ps1 -Investigate. The full sample log is in ' + $DataDir
            Values = @()
        })
}

#endregion

#region Modes ---------------------------------------------------------------------------------------

function Get-PulseSignatureSet {
    $set = Import-PulseSignature -Path $SignatureDirs
    foreach ($p in $set.Problems) { Write-PulseLog ('Signature skipped, {0}: {1}' -f $p.File, $p.Message) }
    return $set
}

function Invoke-PulseOnce {
    $set = Get-PulseSignatureSet
    $sampler = Initialize-PulseSampler
    Write-Host 'Sampling for 5 seconds...'
    $null = Get-PulseSample -Sampler $sampler -Slow -EventQuery @()
    Start-Sleep -Seconds 5
    $m = Get-PulseSample -Sampler $sampler -Slow -EventQuery @(Get-PulseEventQuery -Signatures $set.Signatures)
    $now = Get-Date
    $h = Initialize-PulseHistory
    Add-PulseSample -History $h -Time $now -Metric $m
    Write-Host ''
    Write-Host ('CPU {0:N0}% busy at {1:N0}% of rated speed, {2} C, {3:N1} GB memory free, {4}' -f [double]$m['cpu.util'], [double]$m['cpu.perf'],
        $(if ($m.ContainsKey('temp.c')) { $m['temp.c'] } else { 'no temperature sensor' }), ([double]$m['mem.availMB'] / 1024),
        $(if ($m['power.onBattery'] -eq 1) { 'on battery' } else { 'plugged in' }))
    Write-Host ('Top memory: {0}' -f $sampler.TopMem)
    Write-Host ('Top CPU:    {0}' -f $sampler.TopCpu)
    Write-Host ''
    Write-Host 'Signatures (conditions right now, ignoring how long they must last):'
    foreach ($sig in $set.Signatures) {
        $parts = @(); $i = 0; $all = $true
        $wild = @(@($sig.Conditions) | Where-Object { -not $_.ContainsKey('Event') -and ([string]$_.Metric).Contains('*') })
        if ($wild.Count) {
            Write-Host ('  [ wait] {0}' -f $sig.Id) -ForegroundColor Gray
            Write-Host '         checks every app over time, so it only works while watching' -ForegroundColor DarkGray
            continue
        }
        foreach ($c in @($sig.Conditions)) {
            $i++
            if ($c.ContainsKey('Event')) { $metric = 'event.{0}.{1}' -f $sig.Id, $i; $label = 'events in ' + $c.Window }
            else { $metric = [string]$c.Metric; $label = $metric }
            if ([string]$c.Op -eq 'rising') { $parts += "$label rising: needs $($c.Window) of watching"; $all = $false; continue }
            $r = Test-PulseCondition -History $h -Condition $c -Metric $metric -Now $now -StaleAfter ([timespan]::FromMinutes(1))
            if (-not $r.Met) { $all = $false }
            $parts += ('{0} {1} {2} (now {3})' -f $label, $c.Op, $c.Value, $(if ($null -ne $r.Value) { [math]::Round([double]$r.Value, 1) } else { 'n/a' }))
        }
        $color = if ($all) { 'Yellow' } else { 'Gray' }
        Write-Host ('  [{0}] {1}' -f $(if ($all) { 'MATCH' } else { ' ok  ' }), $sig.Id) -ForegroundColor $color
        foreach ($p in $parts) { Write-Host "         $p" -ForegroundColor DarkGray }
    }
    foreach ($p in $set.Problems) { Write-Host ('  [skip ] {0}: {1}' -f (Split-Path $p.File -Leaf), $p.Message) -ForegroundColor Red }
    Write-Host ('WinPulse itself used {0:N2}% CPU while sampling.' -f [double]$m['self.cpuPct'])
}

function Show-PulseStatus {
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Write-Host ('Scheduled task: {0}' -f $(if ($task) { $task.State } else { 'not installed' }))
    $hb = Read-PulseJson 'heartbeat.json'
    if ($hb) {
        $age = (Get-Date) - (ConvertFrom-PulseStateTime $hb.lastSeen)
        $alive = $age.TotalMinutes -lt 5
        Write-Host ('Watcher: {0}, last seen {1:N0} min ago, version {2}, {3} signatures, own CPU {4:N2}% on average' -f
            $(if ($alive) { 'running' } else { 'NOT running' }), $age.TotalMinutes, $hb.version, $hb.signatures, [double]$hb.selfCpuAvgPct) -ForegroundColor $(if ($alive) { 'Green' } else { 'Red' })
    }
    else { Write-Host 'Watcher: has not run yet.' }
    $alertsFile = Join-Path $DataDir 'alerts.jsonl'
    if (Test-Path -LiteralPath $alertsFile) {
        Write-Host 'Recent alerts:'
        foreach ($line in @(Get-Content -LiteralPath $alertsFile -Tail 10)) {
            $a = $line | ConvertFrom-Json
            Write-Host ('  {0:yyyy-MM-dd HH:mm}  {1}: {2}' -f (ConvertFrom-PulseStateTime $a.Time), $a.Title, $a.Message)
        }
    }
    else { Write-Host 'No alerts yet.' }
    $set = Import-PulseSignature -Path $SignatureDirs
    foreach ($p in $set.Problems) { Write-Host ('Signature skipped, {0}: {1}' -f $p.File, $p.Message) -ForegroundColor Red }
    Write-Host "Logs: $DataDir"
}

function Install-Pulse {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (Test-KitIsAdmin) {
        throw 'Run -Install from a normal PowerShell window, not an elevated one. An elevated window can belong to a different (admin) account, and WinPulse has to run as you for its notifications to reach your desktop.'
    }
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        if ($PSCmdlet.ShouldProcess($TaskName, 'Stop the running watcher before updating')) { Stop-ScheduledTask -TaskName $TaskName }
    }
    $kitDir = Split-Path -Path (Get-Module ScriptKit).Path -Parent
    if ($PSCmdlet.ShouldProcess($ProgramDir, 'Copy WinPulse, its signatures and ScriptKit')) {
        $null = New-Item -ItemType Directory -Path (Join-Path $ProgramDir 'signatures') -Force
        $null = New-Item -ItemType Directory -Path (Join-Path $ProgramDir 'ScriptKit') -Force
        Copy-Item -LiteralPath (Join-Path $scriptDir 'WinPulse.ps1'), (Join-Path $scriptDir 'WinPulse.psm1') -Destination $ProgramDir -Force
        Get-ChildItem -LiteralPath (Join-Path $ProgramDir 'signatures') -Filter '*.psd1' | Remove-Item -Force
        Copy-Item -Path (Join-Path (Join-Path $scriptDir 'signatures') '*.psd1') -Destination (Join-Path $ProgramDir 'signatures') -Force
        Copy-Item -Path (Join-Path $kitDir 'ScriptKit.ps*1') -Destination (Join-Path $ProgramDir 'ScriptKit') -Force
    }
    # Windows PowerShell 5.1 on purpose: it can show real toasts. conhost --headless keeps any
    # console window from flashing up every time the task starts.
    $ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '--headless "{0}" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{1}"' -f $ps51, (Join-Path $ProgramDir 'WinPulse.ps1')
    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\conhost.exe') -Argument $argLine
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([timespan]::Zero) -MultipleInstances IgnoreNew -Priority 7
    # The 5-minute trigger is the watchdog: if the watcher stopped, it starts again; if it is
    # running, the new copy sees it and exits at once.
    $watchdog = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $logon = New-ScheduledTaskTrigger -AtLogOn -User $user
    $desc = "WinPulse $ScriptVersion health watcher. Read-only. Logs in $DataDir."
    if ($PSCmdlet.ShouldProcess($TaskName, "Register scheduled task running as $user at sign-in and every 5 minutes")) {
        try {
            $null = Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Trigger @($logon, $watchdog) -Description $desc -Force
            Write-Host "Registered '$TaskName': starts at sign-in, and every 5 minutes if it isn't running."
        }
        catch {
            # A sign-in trigger can need admin rights for a standard user; the watchdog alone still works.
            $null = Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Trigger $watchdog -Description $desc -Force
            Write-Host "Registered '$TaskName' with the 5-minute trigger only (Windows refused the sign-in trigger: $($_.Exception.Message)). It starts within 5 minutes of signing in."
        }
        Start-ScheduledTask -TaskName $TaskName
        Write-Host "Started. Check it with: powershell -File `"$(Join-Path $ProgramDir 'WinPulse.ps1')`" -Status"
    }
}

function Uninstall-Pulse {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        if ($PSCmdlet.ShouldProcess($TaskName, 'Stop and remove the scheduled task')) {
            Stop-ScheduledTask -TaskName $TaskName
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        }
    }
    if ((Test-Path -LiteralPath $ProgramDir) -and $PSCmdlet.ShouldProcess($ProgramDir, 'Remove the program copy')) {
        Remove-Item -LiteralPath $ProgramDir -Recurse -Force
    }
    Write-Host "Removed. Logs and any personal signatures are kept in $DataDir; delete that folder to remove them too."
}

function Invoke-PulseWatch {
    $created = $false
    $mutex = New-Object System.Threading.Mutex($false, 'Local\WinPulse', [ref]$created)
    if (-not $mutex.WaitOne(0)) { exit 0 }   # already running: the watchdog trigger lands here
    try {
        try { [Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal' } catch { Write-Verbose 'priority not set' }
        $set = Get-PulseSignatureSet
        $sigs = @($set.Signatures)
        $events = @(Get-PulseEventQuery -Signatures $sigs)
        $maxAge = (Get-PulseMaxWindow -Signatures $sigs) + [timespan]::FromMinutes(10)
        $stale = [timespan]::FromSeconds(3 * $IntervalSeconds * $SlowEvery)
        $state = Initialize-PulseState -LastAlert (Read-PulseLastAlert)
        $history = Initialize-PulseHistory
        $sampler = Initialize-PulseSampler
        $started = Get-Date
        Write-PulseLog ('Started WinPulse {0} (pid {1}), {2} signatures, sample every {3} s.' -f $ScriptVersion, $PID, $sigs.Count, $IntervalSeconds)
        Limit-PulseLog
        Test-PulseUnexpectedRestart
        $i = 0; $errors = 0; $selfSum = 0.0; $lastPrune = (Get-Date).Date
        while ($true) {
            $tick = Get-Date
            try {
                $slow = ($i % $SlowEvery) -eq 0
                $m = Get-PulseSample -Sampler $sampler -Slow:$slow -EventQuery $events
                $now = Get-Date
                Add-PulseSample -History $history -Time $now -Metric $m -MaxAge $maxAge
                Write-PulseSampleLog -Time $now -M $m -TopMem $sampler.TopMem -TopCpu $sampler.TopCpu
                $alerts = @(Invoke-PulseEvaluation -Signatures $sigs -History $history -State $state -Now $now -StaleAfter $stale `
                        -GapAfter ([timespan]::FromSeconds([math]::Max(300, 3 * $IntervalSeconds))))
                foreach ($a in $alerts) { Send-PulseAlert $a }
                if ($alerts.Count) { Save-PulseJson 'state.json' @{ LastAlert = $state.LastAlert } }
                $selfSum += [double]$m['self.cpuPct']
                if ($slow) {
                    Save-PulseJson 'heartbeat.json' ([ordered]@{
                            version = $ScriptVersion; pid = $PID; started = $started.ToString('o'); lastSeen = $now.ToString('o')
                            samples = $i + 1; signatures = $sigs.Count; selfCpuAvgPct = [math]::Round($selfSum / ($i + 1), 3)
                            memoryMB = [math]::Round([Diagnostics.Process]::GetCurrentProcess().WorkingSet64 / 1MB)
                        })
                }
                if ($now.Date -gt $lastPrune) { Limit-PulseLog; $lastPrune = $now.Date }
                $errors = 0
            }
            catch {
                $errors++
                Write-PulseLog ('Sample failed ({0} in a row): {1}' -f $errors, $_.Exception.Message)
                if ($errors -ge 20) { Write-PulseLog 'Too many failures in a row, stopping. The task starts it again.'; exit 1 }
            }
            $i++
            $wait = $IntervalSeconds - ((Get-Date) - $tick).TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
        }
    }
    finally {
        Write-PulseLog 'Stopped.'
        if ($script:NotifyIcon) { $script:NotifyIcon.Dispose() }
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
}

#endregion

$null = New-Item -ItemType Directory -Path $DataDir -Force -WhatIf:$false
if ($Once) { Invoke-PulseOnce }
elseif ($Status) { Show-PulseStatus }
elseif ($TestAlert) {
    Show-PulseNotification ([pscustomobject]@{ Title = 'WinPulse test'; Message = 'Notifications work. This is what an alert looks like.'; Fix = 'Nothing to do.'; Severity = 'Info' })
    Write-Host 'Sent a test notification.'
}
elseif ($Install) { Install-Pulse }
elseif ($Uninstall) { Uninstall-Pulse }
else { Invoke-PulseWatch }
