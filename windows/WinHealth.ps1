#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    Read-only health check for a Windows 11 laptop. Writes an HTML and a JSON report.

.DESCRIPTION
    This script changes nothing on the system. The only files it writes are the two
    report files, plus a temporary battery report in %TEMP% that it deletes after reading.
    It only goes online with -VulnScan, to download public vulnerability data.

    Most checks work as a normal user. A few (boot timing, disk wear, DISM and SFC)
    need PowerShell to be run as administrator, and the report marks those as Skipped
    when they could not run.

    The "Ransomware readiness" section adds controlled folder access, Defender's ransomware
    rule and a backup check, then sums up the rows that matter most against ransomware.

    The "Security hardening" section checks the built-in Windows protections that shrink
    a laptop's attack surface (account, Defender, Core isolation, BitLocker, open remote
    access). It only reads settings; each finding says where to change it by hand.

.PARAMETER Deep
    Also run the slower checks: an online search for pending Windows updates, and
    DISM /ScanHealth plus SFC /VerifyOnly (both read-only, both need admin, a few minutes each).

.PARAMETER OutDir
    Where to save the report. Defaults to Documents\WinHealth.

.PARAMETER NoOpen
    Don't open the HTML report in the browser when finished.

.PARAMETER VulnScan
    Also look up known vulnerabilities (CVEs). This goes online:
    - Windows: downloads Microsoft's monthly security update data (api.msrc.microsoft.com)
      and lists the CVEs fixed in builds newer than this PC's.
    - Apps: asks winget which apps are out of date, then looks each one up in the
      NIST National Vulnerability Database (services.nvd.nist.gov). Only app names
      and versions are sent. Apps matched by name alone are flagged as fuzzy matches,
      with steps to confirm them.
    - Drivers: downloads the LOLDrivers list (loldrivers.io, GitHub as a fallback) and
      compares the SHA-256 hash of every kernel driver with it. Nothing is sent.
    - CPU microcode (Intel only): downloads Intel's microcode release notes from GitHub
      and compares the newest revision for this CPU with the one running.
    Without an NVD API key the app lookups are rate limited to about one every 6 seconds.

.PARAMETER NvdItemName
    Name of the Bitwarden item that holds the NVD API key in its password field.
    Default "NVD API Key". The key is read with the Bitwarden CLI (bw) and kept in
    memory only. If the vault is locked, WinHealth offers to unlock it for this run.

.PARAMETER NvdApiKey
    Fallback: pass the NVD API key directly. Not recommended, because the key ends up
    in your PowerShell history and logs. The NVD_API_KEY environment variable is the
    last fallback. Both print a warning when used.

.PARAMETER WindowsMonths
    How many monthly Microsoft security updates to compare against. Default 3.

.PARAMETER MaxApps
    Most outdated apps to look up in NVD. Default 30.

.PARAMETER Investigate
    Investigation mode, for "my PC is slow": instead of the audit, watch the PC for a few
    minutes while you use it normally, then name the likely cause. It samples CPU load and
    speed (throttling), temperature, memory pressure and paging, disk load and latency,
    driver interrupt time, and which apps use CPU, memory and disk, and checks the event log
    for firmware speed limits and app hangs. Read-only, like everything else here.

.PARAMETER Minutes
    How long investigation mode watches. Default 5. Keep using the PC as you normally do
    while it runs, especially whatever feels slow.

.PARAMETER IntervalSeconds
    Seconds between investigation samples. Default 5.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\WinHealth.ps1

.EXAMPLE
    # The PC feels slow: watch it for 10 minutes and name the likely cause.
    powershell -ExecutionPolicy Bypass -File .\WinHealth.ps1 -Investigate -Minutes 10

.EXAMPLE
    # From an admin PowerShell window, with the slower checks:
    powershell -ExecutionPolicy Bypass -File .\WinHealth.ps1 -Deep

.EXAMPLE
    # Add the online vulnerability lookup:
    powershell -ExecutionPolicy Bypass -File .\WinHealth.ps1 -VulnScan

    The NVD API key is read from the Bitwarden item "NVD API Key" if the bw CLI is installed.
#>
# The parameters are read inside functions through script scope, which the analyzer can't see.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')]
[CmdletBinding()]
param(
    [switch]$Deep,
    [string]$OutDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WinHealth'),
    [switch]$NoOpen,
    [switch]$VulnScan,
    [string]$NvdItemName = 'NVD API Key',
    [string]$NvdApiKey,
    [ValidateRange(1, 12)][int]$WindowsMonths = 3,
    [ValidateRange(1, 200)][int]$MaxApps = 30,
    [switch]$Investigate,
    [ValidateRange(1, 60)][int]$Minutes = 5,
    [ValidateRange(2, 60)][int]$IntervalSeconds = 5
)

$ScriptVersion = '0.3.4'
$script:Results = New-Object System.Collections.Generic.List[object]
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# One result row. Status is one of OK, Info, Warn, Problem, Skipped, Error.
# The same shape (id, category, check, status, value, detail, advice, items) is meant
# to be shareable with other checkers, such as the Teams call readiness tool.
function Add-Result {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][ValidateSet('OK', 'Info', 'Warn', 'Problem', 'Skipped', 'Error')][string]$Status,
        [string]$Value = '',
        [string]$Detail = '',
        [string]$Advice = '',
        [object[]]$Items = @()
    )
    $script:Results.Add([pscustomobject]@{
            id       = $Id
            category = $Category
            check    = $Check
            status   = $Status
            value    = $Value
            detail   = $Detail
            advice   = $Advice
            items    = @($Items)
        })
}

function Invoke-Check {
    param([string]$Name, [scriptblock]$Body)
    Write-Host ("  Checking {0}..." -f $Name)
    try {
        & $Body
    }
    catch {
        Add-Result -Id ('error.' + (($Name -replace '\W', '').ToLower())) -Category $Name -Check "$Name check" `
            -Status Error -Value 'The check could not run' -Detail $_.Exception.Message
    }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

function Get-FolderSize([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return [double]0 }
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
    if ($sum) { return [double]$sum }
    return [double]0
}

function Get-EventList([hashtable]$Filter, [int]$Max = 500) {
    # Returns an empty array instead of an error when there are no matching events.
    try { return @(Get-WinEvent -FilterHashtable $Filter -MaxEvents $Max -ErrorAction Stop) }
    catch {
        if ($_.Exception.Message -match 'No events were found' -or $_.FullyQualifiedErrorId -match 'NoMatchingEventsFound') { return @() }
        throw
    }
}

function Get-EventDataValue($WinEvent, [string]$Name) {
    $xml = [xml]$WinEvent.ToXml()
    $node = $xml.Event.EventData.Data | Where-Object { $_.Name -eq $Name } | Select-Object -First 1
    if ($node) { return $node.'#text' }
    return $null
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

function Test-SystemInfo {
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $bios = Get-CimInstance Win32_BIOS

    Add-Result 'system.os' 'System' 'Windows version' Info `
        ('{0} {1} (build {2}.{3})' -f $os.Caption, $cv.DisplayVersion, $cv.CurrentBuild, $cv.UBR)

    Add-Result 'system.model' 'System' 'Laptop model' Info ('{0} {1}' -f $cs.Manufacturer, $cs.Model) `
        -Detail ('BIOS/UEFI {0}, dated {1:yyyy-MM-dd}' -f $bios.SMBIOSBIOSVersion, $bios.ReleaseDate) `
        -Advice 'Firmware and chipset updates come from the laptop maker''s own update app or support page, not always from Windows Update.'

    $up = (Get-Date) - $os.LastBootUpTime
    $upText = '{0} days {1} hours' -f [math]::Floor($up.TotalDays), $up.Hours
    if ($up.TotalDays -gt 14) {
        Add-Result 'system.uptime' 'System' 'Time since last restart' Warn $upText `
            -Advice 'Restart the laptop. With Fast Startup on, Shut down does not fully reset Windows, but Restart does.'
    }
    else {
        Add-Result 'system.uptime' 'System' 'Time since last restart' OK $upText
    }

    $total = [double]$os.TotalVisibleMemorySize * 1KB
    $free = [double]$os.FreePhysicalMemory * 1KB
    $usedPct = [math]::Round(100 * ($total - $free) / $total)
    $memText = '{0}% used of {1}' -f $usedPct, (Format-Size $total)
    $status = 'OK'; $advice = ''
    if ($usedPct -ge 90) { $status = 'Problem'; $advice = 'Memory is nearly full, so Windows is paging to disk. See the memory table under Processes.' }
    elseif ($usedPct -ge 80) { $status = 'Warn'; $advice = 'Memory is getting tight. See which apps use the most under Processes.' }
    Add-Result 'system.memory' 'System' 'Memory in use' $status $memText -Advice $advice
}

function Test-WindowsUpdate {
    $reasons = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $reasons += 'component servicing' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $reasons += 'Windows Update' }
    if ($reasons.Count -gt 0) {
        Add-Result 'updates.reboot' 'Updates' 'Restart pending' Warn 'Yes' -Detail ('Requested by: ' + ($reasons -join ', ')) `
            -Advice 'Restart to finish installing updates.'
    }
    else {
        Add-Result 'updates.reboot' 'Updates' 'Restart pending' OK 'No'
    }

    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $count = $searcher.GetTotalHistoryCount()
    $history = @()
    if ($count -gt 0) { $history = @($searcher.QueryHistory(0, [math]::Min($count, 300))) }

    # Operation 1 = install. ResultCode 2 = succeeded, 4 = failed, 5 = aborted.
    $realUpdates = @($history | Where-Object { $_.Operation -eq 1 -and $_.Title -notmatch 'Security Intelligence|Defender Antivirus|Malicious Software Removal' })
    $lastOk = $realUpdates | Where-Object { $_.ResultCode -eq 2 } | Sort-Object Date -Descending | Select-Object -First 1
    if ($lastOk) {
        $age = [math]::Floor(((Get-Date).ToUniversalTime() - $lastOk.Date).TotalDays)
        $status = 'OK'; $advice = ''
        if ($age -gt 45) { $status = 'Warn'; $advice = 'No update has installed in over 6 weeks. Open Settings > Windows Update and check for updates.' }
        Add-Result 'updates.last' 'Updates' 'Last update installed' $status ('{0} days ago' -f $age) -Detail $lastOk.Title -Advice $advice
    }
    else {
        Add-Result 'updates.last' 'Updates' 'Last update installed' Warn 'None found in history' `
            -Advice 'Open Settings > Windows Update and check for updates.'
    }

    $since = (Get-Date).ToUniversalTime().AddDays(-30)
    $failed = @($realUpdates | Where-Object { $_.ResultCode -in 4, 5 -and $_.Date -gt $since })
    if ($failed.Count -gt 0) {
        $items = $failed | Select-Object -First 10 | ForEach-Object {
            [pscustomobject]@{ Date = $_.Date.ToLocalTime().ToString('yyyy-MM-dd'); Update = $_.Title; HResult = ('0x{0:X8}' -f $_.HResult) }
        }
        Add-Result 'updates.failed' 'Updates' 'Failed updates (30 days)' Warn ([string]$failed.Count) -Items $items `
            -Advice 'If the same update keeps failing, search its error code, or run the Windows Update troubleshooter (Settings > System > Troubleshoot).'
    }
    else {
        Add-Result 'updates.failed' 'Updates' 'Failed updates (30 days)' OK '0'
    }
}

function Test-PendingUpdate {
    # Online search. Read-only, but it can take a minute or two.
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $result = $searcher.Search('IsInstalled=0 and IsHidden=0')
    $updates = @($result.Updates)
    if ($updates.Count -eq 0) {
        Add-Result 'updates.pending' 'Updates' 'Updates waiting to install' OK '0'
        return
    }
    $items = $updates | ForEach-Object {
        [pscustomobject]@{ Update = $_.Title; Optional = [bool]($_.BrowseOnly); Size = (Format-Size ([double]$_.MaxDownloadSize)) }
    }
    $required = @($updates | Where-Object { -not $_.BrowseOnly })
    $status = 'Info'
    if ($required.Count -gt 0) { $status = 'Warn' }
    Add-Result 'updates.pending' 'Updates' 'Updates waiting to install' $status `
        ('{0} ({1} optional)' -f $updates.Count, ($updates.Count - $required.Count)) -Items $items `
        -Advice 'Install from Settings > Windows Update. Optional driver updates are under Advanced options > Optional updates.'
}

function Get-StartupEntry {
    # StartupApproved holds the on/off switch shown in Settings > Apps > Startup.
    # The first byte of each value is even when enabled and odd when disabled.
    $approved = @{}
    foreach ($root in 'HKCU', 'HKLM') {
        foreach ($sub in 'Run', 'Run32', 'StartupFolder') {
            $key = "${root}:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\$sub"
            if (-not (Test-Path $key)) { continue }
            $props = Get-ItemProperty $key
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -like 'PS*') { continue }
                if ($p.Value -is [byte[]] -and $p.Value.Length -gt 0) {
                    $approved["$root|$sub|$($p.Name)"] = (($p.Value[0] -band 1) -eq 0)
                }
            }
        }
    }

    $entries = New-Object System.Collections.Generic.List[object]
    $runKeys = @(
        @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Root = 'HKCU'; Sub = 'Run'; Scope = 'You' },
        @{ Path = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; Root = 'HKLM'; Sub = 'Run'; Scope = 'All users' },
        @{ Path = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Root = 'HKLM'; Sub = 'Run32'; Scope = 'All users' }
    )
    foreach ($rk in $runKeys) {
        if (-not (Test-Path $rk.Path)) { continue }
        $props = Get-ItemProperty $rk.Path
        foreach ($p in $props.PSObject.Properties) {
            if ($p.Name -like 'PS*') { continue }
            $k = "$($rk.Root)|$($rk.Sub)|$($p.Name)"
            $enabled = $true
            if ($approved.ContainsKey($k)) { $enabled = $approved[$k] }
            $entries.Add([pscustomobject]@{ Name = $p.Name; Enabled = $enabled; Scope = $rk.Scope; Source = 'Registry Run key'; Command = [string]$p.Value })
        }
    }

    $folders = @(
        @{ Path = [Environment]::GetFolderPath('Startup'); Root = 'HKCU'; Scope = 'You' },
        @{ Path = [Environment]::GetFolderPath('CommonStartup'); Root = 'HKLM'; Scope = 'All users' }
    )
    foreach ($f in $folders) {
        if (-not $f.Path -or -not (Test-Path -LiteralPath $f.Path)) { continue }
        foreach ($file in Get-ChildItem -LiteralPath $f.Path -File -Force -ErrorAction SilentlyContinue) {
            if ($file.Name -eq 'desktop.ini') { continue }
            $k = "$($f.Root)|StartupFolder|$($file.Name)"
            $enabled = $true
            if ($approved.ContainsKey($k)) { $enabled = $approved[$k] }
            $entries.Add([pscustomobject]@{ Name = $file.BaseName; Enabled = $enabled; Scope = $f.Scope; Source = 'Startup folder'; Command = $file.FullName })
        }
    }

    # Store apps (for example the new Teams, Spotify) register startup tasks here.
    # State: 0 disabled, 1 disabled by you, 2 enabled, 3 disabled by policy, 4 enabled by policy.
    # One package can register several tasks (iCloud has six); show it once, on if any task is on.
    $appData = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
    if (Test-Path $appData) {
        $byPkg = [ordered]@{}
        foreach ($task in Get-ChildItem $appData -ErrorAction SilentlyContinue | Get-ChildItem -ErrorAction SilentlyContinue) {
            $state = (Get-ItemProperty -LiteralPath $task.PSPath -Name State -ErrorAction SilentlyContinue).State
            if ($null -eq $state) { continue }
            $pkg = Split-Path (Split-Path $task.Name -Parent) -Leaf
            $on = ($state -in 2, 4)
            if ($byPkg.Contains($pkg)) { $byPkg[$pkg] = ($byPkg[$pkg] -or $on) } else { $byPkg[$pkg] = $on }
        }
        foreach ($pkg in $byPkg.Keys) {
            $entries.Add([pscustomobject]@{ Name = ($pkg -split '_')[0]; Enabled = $byPkg[$pkg]; Scope = 'You'; Source = 'Store app startup task'; Command = $pkg })
        }
    }
    return $entries
}

function Test-Startup {
    $entries = @(Get-StartupEntry)
    $enabled = @($entries | Where-Object Enabled)
    $items = $entries | Sort-Object @{ Expression = 'Enabled'; Descending = $true }, Name |
        Select-Object Name, Enabled, Scope, Source, Command
    $status = 'OK'; $advice = ''
    if ($enabled.Count -gt 12) { $status = 'Problem' }
    elseif ($enabled.Count -gt 7) { $status = 'Warn' }
    if ($status -ne 'OK') {
        $advice = 'Turn off anything you don''t need at sign-in in Settings > Apps > Startup. It is easy to turn back on there.'
    }
    Add-Result 'startup.apps' 'Startup' 'Apps that start at sign-in' $status `
        ('{0} on, {1} off' -f $enabled.Count, ($entries.Count - $enabled.Count)) -Items $items -Advice $advice

    # Boot timing comes from the Diagnostics-Performance log, which needs admin to read.
    $log = 'Microsoft-Windows-Diagnostics-Performance/Operational'
    try {
        # A normal user can't read this log, but Get-WinEvent then says "No events were found"
        # instead of "access denied". Ask for the log itself first, which does fail honestly.
        $null = Get-WinEvent -ListLog $log -ErrorAction Stop
        $since = (Get-Date).AddDays(-30)
        $boots = Get-EventList @{ LogName = $log; Id = 100; StartTime = $since } 20
        if ($boots.Count -gt 0) {
            $times = $boots | ForEach-Object { [double](Get-EventDataValue $_ 'MainPathBootTime') / 1000 }
            $avg = ($times | Measure-Object -Average).Average
            $last = $times[0]
            $status = 'OK'; $advice = ''
            if ($avg -gt 60) { $status = 'Warn'; $advice = 'Boot is slow. Fewer startup apps and up-to-date drivers usually help most.' }
            Add-Result 'startup.boottime' 'Startup' 'Boot time (until desktop)' $status `
                ('{0:N0} s average over {1} boots' -f $avg, $boots.Count) -Detail ('Last boot: {0:N0} s' -f $last) -Advice $advice
        }
        else {
            Add-Result 'startup.boottime' 'Startup' 'Boot time (until desktop)' Info 'No boot records in the last 30 days'
        }

        $slow = Get-EventList @{ LogName = $log; Id = 101; StartTime = $since } 200
        if ($slow.Count -gt 0) {
            $items = $slow | ForEach-Object {
                [pscustomobject]@{
                    App          = (Get-EventDataValue $_ 'FriendlyName')
                    File         = (Get-EventDataValue $_ 'Name')
                    DelaySeconds = [double](Get-EventDataValue $_ 'DegradationTime') / 1000
                }
            } | Group-Object App | ForEach-Object {
                [pscustomobject]@{
                    App             = $_.Name
                    Times           = $_.Count
                    AvgDelaySeconds = [math]::Round(($_.Group | Measure-Object DelaySeconds -Average).Average, 1)
                }
            } | Sort-Object AvgDelaySeconds -Descending | Select-Object -First 10
            Add-Result 'startup.slowapps' 'Startup' 'Apps that slowed boot (30 days)' Warn ([string]@($items).Count) -Items $items `
                -Advice 'Windows flagged these as slowing boot. If one is a startup app you don''t need, turn it off.'
        }
        else {
            Add-Result 'startup.slowapps' 'Startup' 'Apps that slowed boot (30 days)' OK 'None flagged'
        }
    }
    catch {
        if ($IsAdmin) { throw }
        Add-Result 'startup.boottime' 'Startup' 'Boot time and slow startup apps' Skipped 'Needs admin' `
            -Advice 'Run PowerShell as administrator to see boot times and which apps slow boot.'
    }
}

function Test-Storage {
    $letter = $env:SystemDrive.TrimEnd(':')
    $vol = Get-Volume -DriveLetter $letter
    $freePct = 100 * $vol.SizeRemaining / $vol.Size
    $text = '{0} free of {1} ({2:N0}%)' -f (Format-Size $vol.SizeRemaining), (Format-Size $vol.Size), $freePct
    $status = 'OK'; $advice = ''
    if ($freePct -lt 10 -or $vol.SizeRemaining -lt 15GB) { $status = 'Problem'; $advice = 'Very low space slows Windows and blocks updates. See the cleanup sizes below.' }
    elseif ($freePct -lt 20) { $status = 'Warn'; $advice = 'Space is getting low. See the cleanup sizes below.' }
    Add-Result 'storage.free' 'Storage' ('Free space on {0}:' -f $letter) $status $text -Advice $advice

    foreach ($d in @(Get-PhysicalDisk)) {
        $name = '{0} ({1}, {2}, {3})' -f $d.FriendlyName, $d.MediaType, $d.BusType, (Format-Size $d.Size)
        $status = 'OK'; $advice = ''; $detail = ''
        if ($d.HealthStatus -ne 'Healthy') {
            $status = 'Problem'
            $advice = 'Back up your files now, then check the drive with the laptop maker''s diagnostics.'
        }
        if ($IsAdmin) {
            try {
                $rc = $d | Get-StorageReliabilityCounter -ErrorAction Stop
                $parts = @()
                if ($null -ne $rc.Wear) { $parts += ('wear {0}%' -f $rc.Wear) }
                if ($rc.Temperature) { $parts += ('{0} C' -f $rc.Temperature) }
                if ($rc.PowerOnHours) { $parts += ('{0:N0} power-on hours' -f $rc.PowerOnHours) }
                if ($rc.ReadErrorsUncorrected) { $parts += ('{0} uncorrected read errors' -f $rc.ReadErrorsUncorrected) }
                $detail = $parts -join ', '
                if ($status -eq 'OK' -and (($rc.Wear -ge 80) -or ($rc.ReadErrorsUncorrected -gt 0))) {
                    $status = 'Warn'; $advice = 'The drive is showing wear or errors. Keep backups current.'
                }
            }
            catch { $detail = 'Wear counters not available for this drive' }
        }
        else {
            $detail = 'Run as admin to see wear and temperature'
        }
        Add-Result ('storage.disk.' + $d.DeviceId) 'Storage' 'Drive health' $status ('{0}: {1}' -f $name, $d.HealthStatus) -Detail $detail -Advice $advice
    }

    $places = @(
        @{ Name = 'Your temp folder'; Path = $env:TEMP; How = 'Settings > System > Storage > Temporary files' },
        @{ Name = 'Windows temp folder'; Path = (Join-Path $env:windir 'Temp'); How = 'Settings > System > Storage > Temporary files' },
        @{ Name = 'Downloaded update files'; Path = (Join-Path $env:windir 'SoftwareDistribution\Download'); How = 'Temporary files > Windows Update Cleanup' },
        @{ Name = 'Delivery Optimization cache'; Path = (Join-Path $env:windir 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache'); How = 'Temporary files > Delivery Optimization Files' },
        @{ Name = 'Previous Windows install (Windows.old)'; Path = (Join-Path $env:SystemDrive 'Windows.old'); How = 'Temporary files > Previous Windows installation(s). Removing it ends the 10-day rollback.' },
        @{ Name = 'Downloads folder'; Path = (Join-Path $env:USERPROFILE 'Downloads'); How = 'Review by hand; Storage Sense can also clear old downloads if you turn that on' }
    )
    $items = New-Object System.Collections.Generic.List[object]
    $reclaim = [double]0
    foreach ($p in $places) {
        # Some system folders (Delivery Optimization cache) deny even Test-Path to a normal user.
        try { $exists = Test-Path -LiteralPath $p.Path -ErrorAction Stop }
        catch {
            $items.Add([pscustomobject]@{ Location = $p.Name; Size = 'Needs admin to measure'; HowToClean = $p.How })
            continue
        }
        if (-not $exists) { continue }
        $size = Get-FolderSize $p.Path
        if ($p.Name -ne 'Downloads folder') { $reclaim += $size }
        $items.Add([pscustomobject]@{ Location = $p.Name; Size = (Format-Size $size); HowToClean = $p.How })
    }
    try {
        $shell = New-Object -ComObject Shell.Application
        $rbSize = [double]0
        foreach ($i in $shell.Namespace(10).Items()) { $rbSize += [double]$i.ExtendedProperty('Size') }
        $reclaim += $rbSize
        $items.Add([pscustomobject]@{ Location = 'Recycle Bin'; Size = (Format-Size $rbSize); HowToClean = 'Empty the Recycle Bin' })
    }
    catch { Write-Verbose $_.Exception.Message }

    $status = 'OK'; $advice = ''
    if ($reclaim -gt 10GB) { $status = 'Warn'; $advice = 'You could free a good amount of space with Settings > System > Storage > Temporary files.' }
    elseif ($reclaim -gt 3GB) { $status = 'Info'; $advice = 'Some space can be freed in Settings > System > Storage > Temporary files.' }
    $note = ''
    if (-not $IsAdmin) { $note = 'Some system folders can only be fully measured as admin, so the real total may be higher.' }
    Add-Result 'storage.cleanup' 'Storage' 'Space that cleanup could free' $status ('About ' + (Format-Size $reclaim)) `
        -Detail $note -Items $items -Advice $advice

    $ss = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy' -ErrorAction SilentlyContinue
    $ssOn = $ss -and ($ss.'01' -eq 1)
    if ($ssOn) {
        Add-Result 'storage.storagesense' 'Storage' 'Storage Sense' OK 'On'
    }
    else {
        Add-Result 'storage.storagesense' 'Storage' 'Storage Sense' Info 'Off' `
            -Advice 'Storage Sense can clear temp files and the Recycle Bin automatically. Turn it on in Settings > System > Storage.'
    }
}

function Test-Power {
    $schemeLine = (powercfg /getactivescheme) -join ' '
    $guid = ([regex]::Match($schemeLine, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')).Value
    $name = ([regex]::Match($schemeLine, '\(([^)]+)\)')).Groups[1].Value
    if ($guid -eq '381b4222-f694-41f0-9685-ff5bb260df2e') {
        Add-Result 'power.plan' 'Power' 'Power plan' OK $name
    }
    else {
        Add-Result 'power.plan' 'Power' 'Power plan' Info $name -Detail $guid `
            -Advice 'Windows 11 is tuned for the Balanced plan, with the power mode slider used to trade speed for battery. Custom plans from laptop makers are fine if you chose them on purpose.'
    }

    $modes = @{
        '961cc777-2547-4f9d-8174-7d86181b8a7a' = 'Best power efficiency'
        '00000000-0000-0000-0000-000000000000' = 'Balanced'
        'ded574b5-45a0-4f42-8737-46345c09c238' = 'Best performance'
    }
    $ov = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\User\PowerSchemes' -ErrorAction SilentlyContinue
    if ($ov) {
        $ac = $modes[[string]$ov.ActiveOverlayAcPowerScheme]
        $dc = $modes[[string]$ov.ActiveOverlayDcPowerScheme]
        if (-not $ac) { $ac = 'Balanced' }
        if (-not $dc) { $dc = 'Balanced' }
        Add-Result 'power.mode' 'Power' 'Power mode' Info ('Plugged in: {0}. On battery: {1}' -f $ac, $dc) `
            -Advice 'For more speed when plugged in, set Settings > System > Power & battery > Power mode to Best performance.'
    }

    $bat = @(Get-CimInstance Win32_Battery)
    if ($bat.Count -eq 0) {
        Add-Result 'power.battery' 'Power' 'Battery' Info 'No battery found'
        return
    }
    $xmlPath = Join-Path $env:TEMP ('winhealth-battery-{0}.xml' -f [guid]::NewGuid())
    try {
        powercfg /batteryreport /xml /output "$xmlPath" | Out-Null
        [xml]$x = Get-Content -LiteralPath $xmlPath -Raw
    }
    finally {
        Remove-Item -LiteralPath $xmlPath -Force -ErrorAction SilentlyContinue
    }
    foreach ($b in @($x.BatteryReport.Batteries.Battery)) {
        $design = [double]$b.DesignCapacity
        $full = [double]$b.FullChargeCapacity
        if ($design -le 0) { continue }
        $healthPct = [math]::Round(100 * $full / $design)
        $status = 'OK'; $advice = ''
        if ($healthPct -lt 60) { $status = 'Problem'; $advice = 'The battery holds well under its original charge. A replacement would make a real difference to battery life.' }
        elseif ($healthPct -lt 80) { $status = 'Warn'; $advice = 'The battery has noticeable wear. Many laptop maker apps offer a charge limit (for example 80%) that slows further wear.' }
        $detail = 'Full charge {0:N0} mWh, designed for {1:N0} mWh' -f $full, $design
        if ($b.CycleCount) { $detail += (', {0} charge cycles' -f $b.CycleCount) }
        Add-Result 'power.battery' 'Power' 'Battery health' $status ('{0}% of original capacity' -f $healthPct) -Detail $detail -Advice $advice
    }
}

function Test-Driver {
    $devices = @(Get-CimInstance Win32_PnPEntity | Where-Object { $_.ConfigManagerErrorCode -and $_.ConfigManagerErrorCode -ne 0 })
    # 22 = disabled on purpose, 45 = device not currently connected. Neither is a fault.
    $broken = @($devices | Where-Object { $_.ConfigManagerErrorCode -notin 22, 45 })
    $disabled = @($devices | Where-Object { $_.ConfigManagerErrorCode -eq 22 })
    if ($broken.Count -gt 0) {
        $items = $broken | ForEach-Object { [pscustomobject]@{ Device = $_.Name; Class = $_.PNPClass; ErrorCode = $_.ConfigManagerErrorCode } }
        Add-Result 'drivers.errors' 'Drivers' 'Devices with driver problems' Problem ([string]$broken.Count) -Items $items `
            -Advice 'Open Device Manager and look for the yellow warning icon. Optional driver updates in Windows Update or the laptop maker''s app usually fix these.'
    }
    else {
        Add-Result 'drivers.errors' 'Drivers' 'Devices with driver problems' OK '0'
    }
    if ($disabled.Count -gt 0) {
        $items = $disabled | ForEach-Object { [pscustomobject]@{ Device = $_.Name; Class = $_.PNPClass } }
        Add-Result 'drivers.disabled' 'Drivers' 'Devices turned off in Device Manager' Info ([string]$disabled.Count) -Items $items
    }

    $classes = 'DISPLAY', 'NET', 'BLUETOOTH', 'MEDIA', 'AUDIOENDPOINT', 'CAMERA', 'IMAGE'
    $drv = @(Get-CimInstance Win32_PnPSignedDriver | Where-Object {
            $_.DeviceClass -in $classes -and $_.DriverDate -and $_.DriverProviderName -and $_.DriverProviderName -notmatch '^Microsoft'
        })
    $items = $drv | Sort-Object DriverDate | ForEach-Object {
        [pscustomobject]@{ Device = $_.DeviceName; Class = $_.DeviceClass; Provider = $_.DriverProviderName; Version = $_.DriverVersion; Date = $_.DriverDate.ToString('yyyy-MM-dd') }
    }
    $old = @($drv | Where-Object { $_.DriverDate -lt (Get-Date).AddYears(-3) })
    $status = 'OK'; $advice = ''
    if ($old.Count -gt 0) {
        $status = 'Warn'
        $advice = 'Some graphics, network, audio or camera drivers are over 3 years old. Check the laptop maker''s update app or support page for newer ones.'
    }
    Add-Result 'drivers.age' 'Drivers' 'Graphics, network, audio and camera drivers' $status `
        ('{0} older than 3 years' -f $old.Count) -Items $items -Advice $advice
}

# ---- Kernel drivers: inventory, known-vulnerable names, firmware ----

# File names of kernel drivers that attackers load to switch off security software
# ("bring your own vulnerable driver"). A name match is only a lead: the same name can be a
# fixed build. -VulnScan confirms by SHA-256 hash against the LOLDrivers list.
$KnownBadDriverNames = @{
    'throttlestop.sys'   = 'ThrottleStop (CVE-2025-7771)'
    'rtcore64.sys'       = 'MSI Afterburner / RivaTuner (CVE-2019-16098)'
    'rtcore32.sys'       = 'MSI Afterburner / RivaTuner (CVE-2019-16098)'
    'winring0.sys'       = 'WinRing0, used by many fan, RGB and monitoring tools (CVE-2020-14979)'
    'winring0x64.sys'    = 'WinRing0, used by many fan, RGB and monitoring tools (CVE-2020-14979)'
    'ntiolib.sys'        = 'MSI utilities'
    'ntiolib_x64.sys'    = 'MSI utilities'
    'dbutil_2_3.sys'     = 'Dell firmware update utility (CVE-2021-21551)'
    'gdrv.sys'           = 'Gigabyte utilities (CVE-2018-19320)'
    'iqvw64e.sys'        = 'Intel network adapter diagnostics (CVE-2015-2291)'
    'mhyprot2.sys'       = 'Genshin Impact anti-cheat (CVE-2020-36603)'
    'zam64.sys'          = 'Zemana anti-malware (CVE-2021-31728)'
    'zamguard64.sys'     = 'Zemana anti-malware (CVE-2021-31728)'
    'aswarpot.sys'       = 'Avast anti-rootkit (CVE-2022-26522)'
    'capcom.sys'         = 'Capcom anti-cheat'
    'asio.sys'           = 'ASUS utilities'
    'asio2.sys'          = 'ASUS utilities'
    'asio3.sys'          = 'ASUS utilities'
    'inpoutx64.sys'      = 'InpOut hardware access library'
    'winio64.sys'        = 'WinIo hardware access library'
    'phymemx64.sys'      = 'PhyMem physical memory access'
    'amifldrv64.sys'     = 'AMI firmware flash utility'
    'truesight.sys'      = 'Adlice TrueSight anti-rootkit'
}

# Turns the path forms Windows uses for driver services into a normal file path.
function Resolve-DriverPath([string]$PathName) {
    if (-not $PathName) { return $null }
    $p = $PathName.Trim().Trim('"')
    $root = $env:SystemRoot; if (-not $root) { $root = 'C:\Windows' }
    if ($p -match '^\\\?\?\\') { $p = $p.Substring(4) }
    if ($p -match '^\\SystemRoot\\') { $p = Join-Path $root $p.Substring(12) }
    elseif ($p -match '^%SystemRoot%\\') { $p = Join-Path $root $p.Substring(13) }
    elseif ($p -match '^(System32|SysWOW64)\\') { $p = Join-Path $root $p }
    return [Environment]::ExpandEnvironmentVariables($p)
}

# Every kernel driver Windows knows about (registered services), plus any .sys file in
# System32\drivers that no service points to. Read once and reused by later checks.
function Get-DriverInventory {
    if ($script:DriverInventory) { return $script:DriverInventory }
    $list = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($d in @(Get-CimInstance Win32_SystemDriver)) {
        $path = Resolve-DriverPath $d.PathName
        if (-not $path) { continue }
        $key = $path.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $list.Add([pscustomobject]@{
                Service   = $d.Name
                Name      = $d.DisplayName
                Path      = $path
                FileName  = (Split-Path $path -Leaf).ToLowerInvariant()
                State     = $d.State
                StartMode = $d.StartMode
            })
    }
    $root = $env:SystemRoot; if (-not $root) { $root = 'C:\Windows' }
    $dir = Join-Path $root 'System32\drivers'
    foreach ($f in @(Get-ChildItem -Path $dir -Filter '*.sys' -File -ErrorAction SilentlyContinue)) {
        $key = $f.FullName.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $list.Add([pscustomobject]@{
                Service = ''; Name = ''; Path = $f.FullName; FileName = $f.Name.ToLowerInvariant()
                State = 'Not registered'; StartMode = ''
            })
    }
    $script:DriverInventory = $list.ToArray()
    return $script:DriverInventory
}

# Running, or set to start with Windows, means an attacker can use it without installing anything.
function Test-DriverActive($Driver) {
    return ($Driver.State -eq 'Running' -or $Driver.StartMode -in 'Boot', 'System', 'Auto')
}

function Get-DriverCompany([string]$Path) {
    try { return (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo.CompanyName } catch { return '' }
}

function Test-VulnerableDriverName {
    $inv = @(Get-DriverInventory)
    $hits = @($inv | Where-Object { $KnownBadDriverNames.ContainsKey($_.FileName) -and (Test-Path -LiteralPath $_.Path) })
    if ($hits.Count -eq 0) {
        Add-Result 'drivers.knownbad' 'Drivers' 'Drivers with known-vulnerable names' OK '0' `
            -Detail ('Compared {0} kernel drivers with a built-in list of {1} drivers that attackers are known to abuse. Run with -VulnScan to check every driver by hash against the full LOLDrivers list.' -f $inv.Count, $KnownBadDriverNames.Count)
        return
    }
    $items = $hits | ForEach-Object {
        [pscustomobject]@{
            File = $_.FileName; KnownAs = $KnownBadDriverNames[$_.FileName]; Company = (Get-DriverCompany $_.Path)
            State = $_.State; StartMode = $_.StartMode; Service = $_.Service; Path = $_.Path
        }
    }
    $active = @($hits | Where-Object { Test-DriverActive $_ })
    $value = '{0} found, {1} running or starting with Windows (name match only)' -f $hits.Count, $active.Count
    Add-Result 'drivers.knownbad' 'Drivers' 'Drivers with known-vulnerable names' Warn $value -Items $items `
        -Detail 'Fuzzy match: the file name matches a driver that attackers abuse to turn off security software, but a newer build with the same name may be fixed. Any program on the PC can use a vulnerable driver once it is loaded.' `
        -Advice ('To confirm: run again with -VulnScan (compares the SHA-256 hash with LOLDrivers), or run Get-FileHash -Algorithm SHA256 on the path and search the hash at https://www.loldrivers.io. If it is confirmed, update or uninstall the app that installed it (the Company column says whose it is), then restart. Do not delete the .sys file by hand. Keep Memory integrity and the Microsoft vulnerable driver blocklist on, since they stop many of these from loading.')
}

function Test-Firmware {
    $cat = 'Firmware'
    $bios = Get-CimInstance Win32_BIOS
    $cs = Get-CimInstance Win32_ComputerSystem
    if ($bios.ReleaseDate) {
        $ageYears = ((Get-Date) - $bios.ReleaseDate).TotalDays / 365.25
        Add-Result 'firmware.bios' $cat 'BIOS/UEFI version' Info `
            ('{0}, dated {1:yyyy-MM-dd} ({2:N1} years old)' -f $bios.SMBIOSBIOSVersion, $bios.ReleaseDate, $ageYears) `
            -Detail ('{0} {1}. BIOS updates carry CPU microcode and firmware security fixes. Windows Update installs some of them, but many laptops only get them from the maker''s support page or update app.' -f $cs.Manufacturer, $cs.Model) `
            -Advice 'Every few months, compare this version with the newest on the laptop maker''s support page for this model. Before a BIOS update, save your BitLocker recovery key and plug in the charger.'
    }
    else {
        Add-Result 'firmware.bios' $cat 'BIOS/UEFI version' Info ([string]$bios.SMBIOSBIOSVersion) -Detail 'Windows did not report a release date.'
    }

    $mc = Get-CpuMicrocode
    if (-not $mc) {
        Add-Result 'firmware.microcode' $cat 'CPU microcode' Skipped 'Not reported'
        return
    }
    $detail = '{0}. CPU signature {1}.' -f $mc.CpuName, $mc.SignatureText
    if ($null -ne $mc.BiosRevision -and $mc.BiosRevision -ne $mc.Revision) {
        $detail += ' The BIOS loaded revision 0x{0:x}, and Windows replaced it with a newer one at startup.' -f $mc.BiosRevision
    }
    $advice = ''
    if ($mc.Vendor -eq 'GenuineIntel') { $advice = 'Run with -VulnScan to compare this with Intel''s newest published microcode for this CPU.' }
    Add-Result 'firmware.microcode' $cat 'CPU microcode' Info ('Revision 0x{0:x}' -f $mc.Revision) -Detail $detail -Advice $advice
}

# Running microcode revision from the registry, plus the CPU signature (family-model-stepping).
function Get-CpuMicrocode {
    $key = 'HKLM:\HARDWARE\DESCRIPTION\System\CentralProcessor\0'
    $cur = Get-RegValue $key 'Update Revision'
    if (-not $cur -or $cur.Count -lt 8) { return $null }
    $prev = Get-RegValue $key 'Previous Update Revision'
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $sig = 0
    if ($cpu.ProcessorId -and $cpu.ProcessorId.Length -ge 8) {
        $sig = [Convert]::ToUInt32($cpu.ProcessorId.Substring($cpu.ProcessorId.Length - 8), 16)
    }
    $stepping = $sig -band 0xF
    $model = (($sig -shr 4) -band 0xF) -bor ((($sig -shr 16) -band 0xF) -shl 4)
    $family = (($sig -shr 8) -band 0xF) + (($sig -shr 20) -band 0xFF)
    $biosRev = $null
    if ($prev -and $prev.Count -ge 8) { $biosRev = [BitConverter]::ToUInt32([byte[]]$prev, 4) }
    return [pscustomobject]@{
        Vendor        = $cpu.Manufacturer
        CpuName       = ($cpu.Name -replace '\s+', ' ').Trim()
        Revision      = [BitConverter]::ToUInt32([byte[]]$cur, 4)
        BiosRevision  = $biosRev
        Signature     = '{0:x2}-{1:x2}-{2:x2}' -f $family, $model, $stepping
        SignatureText = '{0:X8} (family-model-stepping {1:x2}-{2:x2}-{3:x2})' -f $sig, $family, $model, $stepping
    }
}

function Test-Process {
    $cores = [Environment]::ProcessorCount
    $sampleSeconds = 3
    $before = @{}
    foreach ($p in Get-Process) { if ($null -ne $p.CPU) { $before[$p.Id] = $p.CPU } }
    Start-Sleep -Seconds $sampleSeconds
    $after = @(Get-Process)

    $cpuRows = foreach ($p in $after) {
        if ($null -eq $p.CPU -or -not $before.ContainsKey($p.Id)) { continue }
        [pscustomobject]@{ Name = $p.ProcessName; Id = $p.Id; CpuPct = [math]::Round(100 * ($p.CPU - $before[$p.Id]) / ($sampleSeconds * $cores), 1) }
    }
    $topCpu = @($cpuRows | Sort-Object CpuPct -Descending | Select-Object -First 8)
    $total = [math]::Round(($cpuRows | Measure-Object CpuPct -Sum).Sum)
    $status = 'OK'; $advice = ''
    if ($total -gt 60) { $status = 'Warn'; $advice = 'The CPU is busy. If you weren''t doing anything heavy, look at the top apps here.' }
    $busy = @($topCpu | Where-Object { $_.CpuPct -ge 20 })
    if ($busy.Count -gt 0 -and $status -eq 'OK') { $status = 'Warn'; $advice = 'One app is using a lot of CPU. If it should be idle, close or restart it.' }
    Add-Result 'processes.cpu' 'Processes' 'CPU use right now' $status ('About {0}% across {1} cores' -f $total, $cores) `
        -Detail ('Measured over {0} seconds. Run with other apps closed for an idle baseline.' -f $sampleSeconds) -Items $topCpu -Advice $advice

    $memRows = $after | Group-Object ProcessName | ForEach-Object {
        $sum = ($_.Group | Measure-Object WorkingSet64 -Sum).Sum
        [pscustomobject]@{ App = $_.Name; Processes = $_.Count; MemoryMB = [math]::Round($sum / 1MB) }
    } | Sort-Object MemoryMB -Descending | Select-Object -First 10
    Add-Result 'processes.memory' 'Processes' 'Apps using the most memory' Info `
        ('{0}: {1:N0} MB' -f $memRows[0].App, $memRows[0].MemoryMB) -Items $memRows `
        -Detail 'Browsers and Teams run as many processes; these are added up per app.'
}

function Test-Security {
    $mp = $null
    try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
    if ($mp -and $mp.AMRunningMode -ne 'Not running') {
        if ($mp.RealTimeProtectionEnabled) {
            Add-Result 'security.realtime' 'Security' 'Microsoft Defender real-time protection' OK 'On'
        }
        else {
            Add-Result 'security.realtime' 'Security' 'Microsoft Defender real-time protection' Problem 'Off' `
                -Advice 'Turn it back on in Windows Security > Virus & threat protection.'
        }
        $age = $mp.AntivirusSignatureAge
        $status = 'OK'; $advice = ''
        if ($age -gt 3) { $status = 'Warn'; $advice = 'Definitions are out of date. Check for updates in Windows Security.' }
        Add-Result 'security.signatures' 'Security' 'Virus definitions age' $status ('{0} days' -f $age) -Advice $advice
        return
    }
    $av = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction SilentlyContinue)
    if ($av.Count -gt 0) {
        Add-Result 'security.av' 'Security' 'Antivirus' Info (($av | ForEach-Object displayName) -join ', ') `
            -Detail 'Microsoft Defender is not the active antivirus.'
    }
    else {
        Add-Result 'security.av' 'Security' 'Antivirus' Problem 'None found' -Advice 'Open Windows Security and turn on Microsoft Defender.'
    }
}

function Test-Stability {
    $since = (Get-Date).AddDays(-30)
    $bsod = Get-EventList @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; Id = 1001; StartTime = $since }
    $dirty = Get-EventList @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $since }
    $crashes = Get-EventList @{ LogName = 'Application'; ProviderName = 'Application Error'; Id = 1000; StartTime = $since } 1000
    $hangs = Get-EventList @{ LogName = 'Application'; ProviderName = 'Application Hang'; Id = 1002; StartTime = $since } 1000

    if ($bsod.Count -gt 0) {
        Add-Result 'stability.bsod' 'Stability' 'Blue screen crashes (30 days)' Problem ([string]$bsod.Count) `
            -Detail ('Most recent: {0:yyyy-MM-dd HH:mm}' -f $bsod[0].TimeCreated) `
            -Advice 'Repeated blue screens usually point to a driver. Update graphics, Wi-Fi and chipset drivers first.'
    }
    else {
        Add-Result 'stability.bsod' 'Stability' 'Blue screen crashes (30 days)' OK '0'
    }

    $status = 'OK'
    if ($dirty.Count -ge 3) { $status = 'Warn' }
    Add-Result 'stability.unexpected' 'Stability' 'Unexpected shutdowns (30 days)' $status ([string]$dirty.Count) `
        -Detail 'Counts times Windows did not shut down cleanly, including holding the power button or a flat battery.'

    $appEvents = @($crashes) + @($hangs)
    if ($appEvents.Count -gt 0) {
        $items = $appEvents | ForEach-Object {
            [pscustomobject]@{ App = [string]$_.Properties[0].Value; Kind = $(if ($_.Id -eq 1000) { 'Crash' } else { 'Hang' }) }
        } | Group-Object App, Kind | ForEach-Object {
            [pscustomobject]@{ App = $_.Group[0].App; Kind = $_.Group[0].Kind; Times = $_.Count }
        } | Sort-Object Times -Descending | Select-Object -First 10
        $status = 'Info'
        if ($appEvents.Count -ge 20) { $status = 'Warn' }
        Add-Result 'stability.apps' 'Stability' 'App crashes and hangs (30 days)' $status ([string]$appEvents.Count) -Items $items `
            -Advice 'An app that crashes often may need an update or a repair from Settings > Apps > Installed apps.'
    }
    else {
        Add-Result 'stability.apps' 'Stability' 'App crashes and hangs (30 days)' OK '0'
    }
}

function Test-SystemFile {
    if (-not $IsAdmin) {
        Add-Result 'sysfiles.dism' 'System files' 'Component store (DISM)' Skipped 'Needs admin' `
            -Advice 'Run PowerShell as administrator with -Deep to include this.'
        Add-Result 'sysfiles.sfc' 'System files' 'System file check (SFC)' Skipped 'Needs admin' `
            -Advice 'Run PowerShell as administrator with -Deep to include this.'
        return
    }

    Write-Host '    DISM /ScanHealth (read-only, a few minutes)...'
    $dism = (& dism.exe /Online /Cleanup-Image /ScanHealth /English 2>&1) -join "`n"
    if ($dism -match 'No component store corruption detected') {
        Add-Result 'sysfiles.dism' 'System files' 'Component store (DISM)' OK 'No corruption found'
    }
    elseif ($dism -match 'component store is repairable') {
        Add-Result 'sysfiles.dism' 'System files' 'Component store (DISM)' Problem 'Corruption found, repairable' `
            -Advice 'Repair with: DISM /Online /Cleanup-Image /RestoreHealth, then sfc /scannow (admin). Fix mode will offer this.'
    }
    else {
        Add-Result 'sysfiles.dism' 'System files' 'Component store (DISM)' Warn 'Unclear result' -Detail ((($dism.Trim() -split "`n") | Select-Object -Last 3) -join ' ')
    }

    Write-Host '    SFC /VerifyOnly (read-only, a few minutes)...'
    $prev = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.Encoding]::Unicode
        $sfc = ((& sfc.exe /verifyonly 2>&1) -join ' ') -replace "`0", ''
    }
    finally { [Console]::OutputEncoding = $prev }
    if ($sfc -match 'did not find any integrity violations') {
        Add-Result 'sysfiles.sfc' 'System files' 'System file check (SFC)' OK 'No problems found'
    }
    elseif ($sfc -match 'found integrity violations') {
        Add-Result 'sysfiles.sfc' 'System files' 'System file check (SFC)' Problem 'Damaged system files found' `
            -Advice 'Repair with DISM /RestoreHealth then sfc /scannow (admin). Details are in C:\Windows\Logs\CBS\CBS.log.'
    }
    else {
        Add-Result 'sysfiles.sfc' 'System files' 'System file check (SFC)' Warn 'Unclear result' `
            -Detail 'See C:\Windows\Logs\CBS\CBS.log for details.'
    }
}

# ---------------------------------------------------------------------------
# Security hardening (read-only). Based on the endpoint and identity layers of
# the LASR attack surface reduction map, narrowed to one Windows 11 laptop.
# Every check reads settings only; advice says where to change them by hand.
# ---------------------------------------------------------------------------

function Get-RegValue([string]$Path, [string]$Name) {
    # Returns $null when the key or value does not exist.
    try { return (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name } catch { return $null }
}

$HardeningCategory = 'Security hardening'

function Test-HardeningAccount {
    $cat = $HardeningCategory

    # Is the signed-in user a member of Administrators? whoami lists the group even when
    # UAC filters it out of a non-elevated window ("Group used for deny only").
    $groups = (whoami /groups) -join "`n"
    if ($groups -match 'S-1-5-32-544') {
        Add-Result 'hardening.dailyadmin' $cat 'Day-to-day account is an administrator' Warn 'Yes' `
            -Detail 'Malware that runs as you can take over the whole PC after one UAC click.' `
            -Advice 'Create a separate local admin account (Settings > Accounts > Other users), then change this account to Standard user. You will type the admin password when something needs it.'
    }
    else {
        Add-Result 'hardening.dailyadmin' $cat 'Day-to-day account is an administrator' OK 'No (standard user)'
    }

    $admins = $null
    try { $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop) } catch { Write-Verbose $_.Exception.Message }
    if ($admins) {
        $items = $admins | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Type = [string]$_.ObjectClass; Source = [string]$_.PrincipalSource } }
        Add-Result 'hardening.admins' $cat 'Accounts in the Administrators group' Info ([string]$admins.Count) -Items $items `
            -Advice 'Remove any admin account you don''t recognise or no longer use.'
    }

    $lua = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'EnableLUA'
    $prompt = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' 'ConsentPromptBehaviorAdmin'
    if ($lua -eq 0) {
        Add-Result 'hardening.uac' $cat 'User Account Control (UAC)' Problem 'Off' `
            -Advice 'Turn UAC back on: search "Change User Account Control settings", pick the default level, and restart.'
    }
    elseif ($prompt -eq 0) {
        Add-Result 'hardening.uac' $cat 'User Account Control (UAC)' Warn 'Never notify' `
            -Advice 'Raise UAC to the default level: search "Change User Account Control settings".'
    }
    else {
        Add-Result 'hardening.uac' $cat 'User Account Control (UAC)' OK 'On'
    }

    # Account type: Microsoft account, work/school (Entra ID) or local.
    $kind = 'Local account'
    try {
        $me = Get-LocalUser -SID ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value) -ErrorAction Stop
        if ([string]$me.PrincipalSource -eq 'MicrosoftAccount') { $kind = 'Microsoft account' }
    }
    catch { $kind = 'Work or school account' }   # Entra ID users are not in the local user list
    $advice = 'Turn on two-step verification for this account (account.microsoft.com/security) so a stolen password alone is not enough.'
    if ($kind -eq 'Local account') { $advice = 'A local account has no MFA. Consider signing in with a Microsoft account that has two-step verification, plus Windows Hello.' }
    Add-Result 'hardening.accounttype' $cat 'Sign-in account type' Info $kind -Advice $advice `
        -Detail 'Whether MFA is on for the account can''t be read from the PC.'

    # Windows Hello enrolment is only readable by SYSTEM, so this one points the user to Settings.
    Add-Result 'hardening.hello' $cat 'Windows Hello' Info 'Check by hand' `
        -Detail 'Windows does not let a script see whether Hello is set up.' `
        -Advice 'Settings > Accounts > Sign-in options: set up face, fingerprint or a PIN, and turn on "For improved security, only allow Windows Hello sign-in".'
}

function Test-HardeningDefender {
    $cat = $HardeningCategory

    # Smart App Control: 0 off, 1 on, 2 evaluation.
    $sac = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' 'VerifiedAndReputablePolicyState'
    switch ($sac) {
        1 { Add-Result 'hardening.sac' $cat 'Smart App Control' OK 'On' }
        2 {
            Add-Result 'hardening.sac' $cat 'Smart App Control' Info 'Evaluation' `
                -Detail 'Windows is watching how you use the PC and will turn it on or off by itself.'
        }
        0 {
            Add-Result 'hardening.sac' $cat 'Smart App Control' Info 'Off' `
                -Detail 'Once off, it can only be turned back on by resetting or reinstalling Windows. Leave this as information, not a to-do.'
        }
        default { Add-Result 'hardening.sac' $cat 'Smart App Control' Skipped 'Not available on this Windows version' }
    }

    $mp = $null; $pref = $null
    try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
    try { $pref = Get-MpPreference -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
    if (-not $mp -or $mp.AMRunningMode -eq 'Not running') {
        Add-Result 'hardening.defender' $cat 'Microsoft Defender settings' Skipped 'Defender is not the active antivirus'
        return
    }

    if ($mp.IsTamperProtected) {
        Add-Result 'hardening.tamper' $cat 'Tamper Protection' OK 'On'
    }
    else {
        Add-Result 'hardening.tamper' $cat 'Tamper Protection' Warn 'Off' `
            -Advice 'Windows Security > Virus & threat protection > Manage settings > Tamper Protection: On. It stops malware from switching Defender off.'
    }

    if ($pref) {
        $status = 'OK'; $value = 'On'; $advice = ''
        if ($pref.MAPSReporting -eq 0) {
            $status = 'Warn'; $value = 'Off'
            $advice = 'Windows Security > Virus & threat protection > Manage settings > Cloud-delivered protection: On.'
        }
        Add-Result 'hardening.cloud' $cat 'Cloud-delivered protection' $status $value -Advice $advice

        $status = 'OK'; $value = 'On'; $advice = ''
        if ($pref.PUAProtection -eq 2) { $value = 'Audit only'; $status = 'Warn' }
        elseif ($pref.PUAProtection -ne 1) { $value = 'Off'; $status = 'Warn' }
        if ($status -ne 'OK') { $advice = 'Windows Security > App & browser control > Reputation-based protection > Potentially unwanted app blocking: On, with Block apps and Block downloads.' }
        Add-Result 'hardening.pua' $cat 'Potentially unwanted app blocking' $status $value -Advice $advice

        $np = switch ($pref.EnableNetworkProtection) { 1 { 'On' } 2 { 'Audit only' } default { 'Off' } }
        Add-Result 'hardening.netprot' $cat 'Network protection' $(if ($np -eq 'On') { 'OK' } else { 'Info' }) $np `
            -Detail 'Blocks connections to known malicious sites from any app, not only the browser.' `
            -Advice $(if ($np -ne 'On') { 'Can be turned on from an admin PowerShell with Set-MpPreference -EnableNetworkProtection Enabled (a later -Fix step).' } else { '' })

        # Attack Surface Reduction rules. Actions: 0 off, 1 block, 2 audit, 6 warn.
        $asrNames = @{
            '56a863a9-875e-4185-98a7-b882c64b5ce5' = 'Block abuse of exploited vulnerable signed drivers'
            '7674ba52-37eb-4a4f-a9a1-f0f9a1619a2c' = 'Block Adobe Reader from creating child processes'
            'd4f940ab-401b-4efc-aadc-ad5f3c50688a' = 'Block all Office applications from creating child processes'
            '9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2' = 'Block credential stealing from LSASS'
            'be9ba2d9-53ea-4cdc-84e5-9b1eeee46550' = 'Block executable content from email client and webmail'
            '01443614-cd74-433a-b99e-2ecdc07bfc25' = 'Block executables unless they meet prevalence, age or trusted list'
            '5beb7efe-fd9a-4556-801d-275e5ffc04cc' = 'Block execution of potentially obfuscated scripts'
            'd3e037e1-3eb8-44c8-a917-57927947596d' = 'Block JavaScript or VBScript from launching downloaded content'
            '3b576869-a4ec-4529-8536-b80a7769e899' = 'Block Office applications from creating executable content'
            '75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84' = 'Block Office applications from injecting code into other processes'
            '26190899-1602-49e8-8b27-eb1d0a1ce869' = 'Block Office communication app from creating child processes'
            'e6db77e5-3df2-4cf1-b95a-636979351e5b' = 'Block persistence through WMI event subscription'
            'd1e49aac-8f56-4280-b9ba-993a6d77406c' = 'Block process creations from PSExec and WMI commands'
            '33ddedf1-c6e0-47cb-833e-de6133960387' = 'Block rebooting machine in Safe Mode'
            'b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4' = 'Block untrusted and unsigned processes that run from USB'
            'c0033c00-d16d-4114-a5a0-dc9b3a7d2ceb' = 'Block use of copied or impersonated system tools'
            'a8f5898e-1dc8-49a9-9878-85004b8a61e6' = 'Block Webshell creation for Servers'
            '92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b' = 'Block Win32 API calls from Office macros'
            'c1db55ab-c21a-4637-bb3f-a12568109d35' = 'Use advanced protection against ransomware'
        }
        $ids = @($pref.AttackSurfaceReductionRules_Ids)
        $acts = @($pref.AttackSurfaceReductionRules_Actions)
        $rows = @()
        for ($i = 0; $i -lt $ids.Count; $i++) {
            if (-not $ids[$i]) { continue }
            $id = ([string]$ids[$i]).ToLower()
            $mode = switch ([int]$acts[$i]) { 1 { 'Block' } 2 { 'Audit' } 6 { 'Warn' } default { 'Off' } }
            $name = $asrNames[$id]; if (-not $name) { $name = $id }
            $rows += [pscustomobject]@{ Rule = $name; Mode = $mode }
        }
        $blocking = @($rows | Where-Object { $_.Mode -in 'Block', 'Warn' }).Count
        $missing = $asrNames.Keys | Where-Object { $_ -notin @($ids | ForEach-Object { ([string]$_).ToLower() }) } |
            ForEach-Object { [pscustomobject]@{ Rule = $asrNames[$_]; Mode = 'Not set' } }
        $all = @($rows) + @($missing | Sort-Object Rule)
        Add-Result 'hardening.asr' $cat 'Attack Surface Reduction rules' $(if ($blocking -ge 5) { 'OK' } else { 'Info' }) `
            ('{0} of {1} blocking or warning' -f $blocking, $asrNames.Count) -Items $all `
            -Detail 'These rules stop common tricks such as Office macros starting programs or tools reading saved passwords from memory. None are on by default, and there is no switch for them in Windows Security.' `
            -Advice $(if ($blocking -lt 5) { 'A good home starting set: credential stealing from LSASS, vulnerable signed drivers, executable content from email, obfuscated scripts, Office child processes, WMI persistence. Turning them on is planned for -Fix mode; try Audit first.' } else { '' })
    }

    $ss = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'SmartScreenEnabled'
    $ssPolicy = Get-RegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableSmartScreen'
    if ($ss -eq 'Off' -or $ssPolicy -eq 0) {
        Add-Result 'hardening.smartscreen' $cat 'SmartScreen for apps and files' Warn 'Off' `
            -Advice 'Windows Security > App & browser control > Reputation-based protection > Check apps and files: On.'
    }
    else {
        Add-Result 'hardening.smartscreen' $cat 'SmartScreen for apps and files' OK 'On'
    }
}

function Test-HardeningDevice {
    $cat = $HardeningCategory

    $dg = $null
    try { $dg = Get-CimInstance -Namespace 'root/Microsoft/Windows/DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
    $running = @(); if ($dg) { $running = @($dg.SecurityServicesRunning) }

    # Memory integrity (HVCI). Prefer what is actually running; fall back to the setting.
    $hvciSet = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' 'Enabled'
    if ($running -contains 2) {
        Add-Result 'hardening.hvci' $cat 'Memory integrity (Core isolation)' OK 'On'
    }
    elseif ($hvciSet -eq 1) {
        Add-Result 'hardening.hvci' $cat 'Memory integrity (Core isolation)' Warn 'Turned on but not running' `
            -Advice 'Restart the laptop. If it still is not running, Windows Security > Device security > Core isolation lists the drivers that block it.'
    }
    else {
        Add-Result 'hardening.hvci' $cat 'Memory integrity (Core isolation)' Warn 'Off' `
            -Advice 'Windows Security > Device security > Core isolation details > Memory integrity: On, then restart. If a driver blocks it, the page names the driver; update or remove it first.'
    }

    # LSA protection: RunAsPPL 1 or 2 = on.
    $ppl = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' 'RunAsPPL'
    if ($ppl -in 1, 2) {
        Add-Result 'hardening.lsa' $cat 'Local Security Authority protection' OK 'On'
    }
    else {
        Add-Result 'hardening.lsa' $cat 'Local Security Authority protection' Warn 'Off' `
            -Detail 'Stops other programs from reading sign-in secrets out of the LSA process.' `
            -Advice 'Windows Security > Device security > Core isolation details > Local Security Authority protection: On, then restart.'
    }

    $vdb = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Config' 'VulnerableDriverBlocklistEnable'
    if ($vdb -eq 0) {
        Add-Result 'hardening.driverblock' $cat 'Microsoft vulnerable driver blocklist' Warn 'Off' `
            -Advice 'Windows Security > Device security > Core isolation details > Microsoft Vulnerable Driver Blocklist: On.'
    }
    else {
        Add-Result 'hardening.driverblock' $cat 'Microsoft vulnerable driver blocklist' OK 'On'
    }

    $sb = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' 'UEFISecureBootEnabled'
    if ($sb -eq 1) {
        Add-Result 'hardening.secureboot' $cat 'Secure Boot' OK 'On'
    }
    elseif ($sb -eq 0) {
        Add-Result 'hardening.secureboot' $cat 'Secure Boot' Problem 'Off' `
            -Advice 'Turn Secure Boot on in the laptop''s UEFI/BIOS setup. Make sure your BitLocker recovery key is saved first, since firmware changes can ask for it.'
    }
    else {
        Add-Result 'hardening.secureboot' $cat 'Secure Boot' Skipped 'Not reported (legacy BIOS mode?)'
    }

    if ($IsAdmin) {
        $tpm = $null
        try { $tpm = Get-CimInstance -Namespace 'root/cimv2/Security/MicrosoftTpm' -ClassName Win32_Tpm -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
        if ($tpm -and $tpm.IsEnabled_InitialValue -and $tpm.IsActivated_InitialValue) {
            Add-Result 'hardening.tpm' $cat 'TPM' OK ('Ready, version {0}' -f (([string]$tpm.SpecVersion -split ',')[0]))
        }
        else {
            Add-Result 'hardening.tpm' $cat 'TPM' Problem 'Not found or not ready' -Advice 'Turn the TPM (often called PTT or fTPM) on in UEFI/BIOS setup.'
        }
    }
    else {
        Add-Result 'hardening.tpm' $cat 'TPM' Skipped 'Needs admin'
    }

    if ($running -contains 1) {
        Add-Result 'hardening.credguard' $cat 'Credential Guard' OK 'Running'
    }
    elseif ($dg) {
        Add-Result 'hardening.credguard' $cat 'Credential Guard' Info 'Not running' `
            -Detail 'Only on Windows 11 Pro/Enterprise/Education. On by default on many 22H2+ Enterprise installs; optional on a personal laptop.'
    }
}

function Test-HardeningDisk {
    $cat = $HardeningCategory
    $drive = $env:SystemDrive
    $state = $null; $how = ''

    if ($IsAdmin) {
        try {
            $bl = Get-BitLockerVolume -MountPoint $drive -ErrorAction Stop
            if ([string]$bl.ProtectionStatus -eq 'On') { $state = 'On' }
            elseif ([string]$bl.VolumeStatus -eq 'FullyDecrypted') { $state = 'Off' }
            elseif ([string]$bl.VolumeStatus -eq 'EncryptionInProgress') { $state = 'Encrypting' }
            elseif ([string]$bl.VolumeStatus -eq 'DecryptionInProgress') { $state = 'Decrypting' }
            else { $state = 'Suspended' }
            $how = ('{0}, {1}' -f $bl.EncryptionMethod, $bl.VolumeStatus)
        }
        catch { Write-Verbose $_.Exception.Message }
    }
    if (-not $state) {
        # Works without admin. 1 on, 2 off, 3 encrypting, 4 decrypting, 5 suspended, 6 on (locked).
        try {
            $v = (New-Object -ComObject Shell.Application).NameSpace($drive + '\').Self.ExtendedProperty('System.Volume.BitLockerProtection')
            $state = switch ($v) { 1 { 'On' } 6 { 'On' } 2 { 'Off' } 3 { 'Encrypting' } 4 { 'Decrypting' } 5 { 'Suspended' } default { $null } }
        }
        catch { Write-Verbose $_.Exception.Message }
    }

    switch ($state) {
        'On' { Add-Result 'hardening.bitlocker' $cat ("Drive encryption ($drive)") OK 'On' -Detail $how `
                -Advice 'Make sure the recovery key is saved somewhere other than this laptop (account.microsoft.com/devices/recoverykey for a Microsoft account).' }
        'Decrypting' { Add-Result 'hardening.bitlocker' $cat ("Drive encryption ($drive)") Warn 'Decrypting now' -Detail $how `
                -Advice 'Encryption is being removed. If you did not start this, turn it back on once it finishes.' }
        'Encrypting' { Add-Result 'hardening.bitlocker' $cat ("Drive encryption ($drive)") Info 'Encrypting now' -Detail $how }
        'Suspended' { Add-Result 'hardening.bitlocker' $cat ("Drive encryption ($drive)") Warn 'Suspended' -Detail $how `
                -Advice 'Protection is paused (usually for a BIOS update). Resume it from Control Panel > BitLocker Drive Encryption, or restart.' }
        'Off' { Add-Result 'hardening.bitlocker' $cat ("Drive encryption ($drive)") Problem 'Off' `
                -Detail 'Anyone who takes the laptop can read the disk.' `
                -Advice 'Settings > Privacy & security > Device encryption (Home), or Control Panel > BitLocker Drive Encryption (Pro). Save the recovery key before you start.' }
        default { Add-Result 'hardening.bitlocker' $cat ("Drive encryption ($drive)") Skipped 'Could not read; run as admin' }
    }
}

function Test-HardeningExposure {
    $cat = $HardeningCategory

    $rdp = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections'
    if ($rdp -eq 0) {
        $nla = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' 'UserAuthentication'
        Add-Result 'hardening.rdp' $cat 'Remote Desktop (incoming)' Warn 'On' `
            -Detail $(if ($nla -eq 1) { 'Network Level Authentication is on.' } else { 'Network Level Authentication is OFF.' }) `
            -Advice 'If you don''t connect to this laptop remotely, turn it off: Settings > System > Remote Desktop.'
    }
    else {
        Add-Result 'hardening.rdp' $cat 'Remote Desktop (incoming)' OK 'Off'
    }

    $ra = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Remote Assistance' 'fAllowToGetHelp'
    if ($ra -eq 1) {
        Add-Result 'hardening.remoteassist' $cat 'Remote Assistance' Info 'Allowed' `
            -Detail 'Scammers use this to get "support" access.' `
            -Advice 'If you don''t use it: search "Allow Remote Assistance invitations" and untick it.'
    }
    else {
        Add-Result 'hardening.remoteassist' $cat 'Remote Assistance' OK 'Not allowed'
    }

    # SMBv1: the optional feature needs admin to read; without admin, look for the SMB1 client driver.
    $smb1 = $null
    if ($IsAdmin) {
        try { $smb1 = ((Get-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -ErrorAction Stop).State -eq 'Enabled') } catch { Write-Verbose $_.Exception.Message }
    }
    if ($null -eq $smb1) {
        $start = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\mrxsmb10' 'Start'
        $smb1 = ($null -ne $start -and $start -ne 4)
    }
    if ($smb1) {
        Add-Result 'hardening.smb1' $cat 'SMBv1 file sharing protocol' Problem 'Installed' `
            -Detail 'SMBv1 is the old protocol WannaCry spread through.' `
            -Advice 'Search "Turn Windows features on or off", untick SMB 1.0/CIFS File Sharing Support, restart.'
    }
    else {
        Add-Result 'hardening.smb1' $cat 'SMBv1 file sharing protocol' OK 'Not installed'
    }

    $fw = @()
    try { $fw = @(Get-NetFirewallProfile -ErrorAction Stop) } catch { Write-Verbose $_.Exception.Message }
    if ($fw.Count -gt 0) {
        $off = @($fw | Where-Object { -not $_.Enabled } | ForEach-Object Name)
        if ($off.Count -gt 0) {
            Add-Result 'hardening.firewall' $cat 'Windows Firewall' Problem ('Off for: ' + ($off -join ', ')) `
                -Advice 'Windows Security > Firewall & network protection: turn it on for every network type.'
        }
        else {
            Add-Result 'hardening.firewall' $cat 'Windows Firewall' OK 'On for all profiles'
        }
    }

    # Remote access tools: useful when you put them there, a top attack path when you forgot them.
    $pattern = 'TeamViewer|AnyDesk|RustDesk|Splashtop|LogMeIn|GoTo Resolve|ScreenConnect|ConnectWise Control|UltraViewer|Chrome Remote Desktop|RealVNC|VNC Server|TightVNC|UltraVNC|Parsec|Supremo|DWService|Atera|NinjaRMM|Zoho Assist'
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $found = @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match $pattern } |
        Sort-Object DisplayName -Unique |
        ForEach-Object { [pscustomobject]@{ App = $_.DisplayName; Version = $_.DisplayVersion; Publisher = $_.Publisher } })
    if ($found.Count -gt 0) {
        Add-Result 'hardening.remotetools' $cat 'Remote access apps installed' Warn ([string]$found.Count) -Items $found `
            -Advice 'Uninstall any you don''t actively use (Settings > Apps > Installed apps). Keep the ones you need updated and protected with a strong password or 2FA.'
    }
    else {
        Add-Result 'hardening.remotetools' $cat 'Remote access apps installed' OK 'None found'
    }

    $storeOff = Get-RegValue 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' 'AutoDownload'
    if ($storeOff -eq 2) {
        Add-Result 'hardening.storeupdates' $cat 'Microsoft Store app updates' Warn 'Turned off by policy' `
            -Advice 'Store apps will not update by themselves. Remove the policy, or update from Microsoft Store > Library regularly.'
    }
    else {
        Add-Result 'hardening.storeupdates' $cat 'Microsoft Store app updates' Info 'Not blocked' `
            -Advice 'Check Microsoft Store > profile > Settings > App updates is On. For other apps, "winget upgrade" lists what has newer versions.'
    }
}

# ---------------------------------------------------------------------------
# Ransomware readiness (read-only). Adds what the hardening checks leave out
# (controlled folder access, the ransomware rule, backups), then sums up the rows
# that matter most for ransomware without checking anything twice.
# ---------------------------------------------------------------------------

$RansomCategory = 'Ransomware readiness'

# The person signed in at the console. An elevated window can run as a separate admin
# account (finding F1), so per-user settings are read from the console user's profile and
# registry hive instead of the current account's.
function Get-ConsoleUserContext {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent()
    $ctx = [pscustomobject]@{
        Name = $me.Name; Sid = $me.User.Value; Profile = $env:USERPROFILE; RegRoot = 'HKCU:'; IsOther = $false; Note = ''
    }
    $console = $null
    try { $console = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName } catch { Write-Verbose $_.Exception.Message }
    if (-not $console -or $console -eq $me.Name) { return $ctx }
    try {
        $sid = (New-Object Security.Principal.NTAccount($console)).Translate([Security.Principal.SecurityIdentifier]).Value
        $prof = (Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop).LocalPath
        if ($sid -and $prof -and (Test-Path "Registry::HKEY_USERS\$sid")) {
            $ctx.Name = $console; $ctx.Sid = $sid; $ctx.Profile = $prof; $ctx.RegRoot = "Registry::HKEY_USERS\$sid"; $ctx.IsOther = $true
            $ctx.Note = 'Per-user backup settings were read for {0}, the signed-in user, not {1}, the account running this window.' -f $console, $me.Name
            return $ctx
        }
    }
    catch { Write-Verbose $_.Exception.Message }
    $ctx.Note = 'This window runs as {0} but {1} is signed in, and WinHealth could not read {1}''s settings. Per-user backup results below are for {0}; run WinHealth from a normal window to check {1}.' -f $me.Name, $console
    return $ctx
}

# Newest write time of any file under a folder, or $null.
function Get-NewestWrite([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $f = Get-ChildItem -LiteralPath $Path -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($f) { return $f.LastWriteTime }
    return $null
}

# Backup apps found in the installed-programs list. Detection only: WinHealth never runs them.
$BackupAppPattern = 'Kopia|Veeam Agent|Macrium|Acronis|Duplicati|Backblaze|\bArq\b|AOMEI Backupper|EaseUS Todo|Paragon Backup|Carbonite|IDrive|Cobian|SyncBack|Duplicacy|UrBackup|Restic'

function Test-RansomBackup($Ctx) {
    $cat = $RansomCategory
    $found = New-Object System.Collections.Generic.List[object]
    $stale = $false

    # Kopia (planned for this laptop): repository config and log activity in the user's profile.
    $kopiaCfg = Join-Path $Ctx.Profile 'AppData\Roaming\kopia\repository.config'
    if (Test-Path -LiteralPath $kopiaCfg) {
        $type = 'unknown storage'
        try { $type = ([IO.File]::ReadAllText($kopiaCfg) | ConvertFrom-Json).storage.type } catch { Write-Verbose $_.Exception.Message }
        $last = Get-NewestWrite (Join-Path $Ctx.Profile 'AppData\Local\kopia')
        $found.Add([pscustomobject]@{ Backup = 'Kopia'; Where = "repository on $type"; LastActivity = $(if ($last) { $last.ToString('yyyy-MM-dd') } else { 'unknown' }) })
        if ($last -and $last -lt (Get-Date).AddDays(-14)) { $stale = $true }
    }

    # File History: configured when its config files exist in the user's profile.
    $fhDir = Join-Path $Ctx.Profile 'AppData\Local\Microsoft\Windows\FileHistory\Configuration'
    if (Test-Path -LiteralPath (Join-Path $fhDir 'Config1.xml')) {
        $last = Get-NewestWrite $fhDir
        $found.Add([pscustomobject]@{ Backup = 'File History'; Where = 'external drive or network folder'; LastActivity = $(if ($last) { $last.ToString('yyyy-MM-dd') } else { 'unknown' }) })
        if ($last -and $last -lt (Get-Date).AddDays(-14)) { $stale = $true }
    }

    # Backup and Restore (Windows 7): event 4 is a successful backup.
    $ev = @(Get-EventList @{ LogName = 'Microsoft-Windows-Backup'; Id = 4 } 1)
    if ($ev.Count -gt 0) {
        $found.Add([pscustomobject]@{ Backup = 'Backup and Restore (Windows 7)'; Where = 'backup drive'; LastActivity = $ev[0].TimeCreated.ToString('yyyy-MM-dd') })
        if ($ev[0].TimeCreated -lt (Get-Date).AddDays(-14)) { $stale = $true }
    }

    # Third-party backup apps.
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        ($Ctx.RegRoot + '\Software\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $apps = @(Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match $BackupAppPattern } | Select-Object -ExpandProperty DisplayName -Unique)
    foreach ($a in $apps) {
        if ($a -match 'Kopia' -and ($found | Where-Object Backup -eq 'Kopia')) { continue }
        $found.Add([pscustomobject]@{ Backup = $a; Where = 'installed app (WinHealth cannot see its schedule)'; LastActivity = 'unknown' })
    }

    # OneDrive folder backup: Documents redirected into OneDrive.
    $docs = Get-RegValue ($Ctx.RegRoot + '\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders') 'Personal'
    $oneDrive = [bool]($docs -and $docs -match 'OneDrive')

    $detail = 'Ransomware encrypts every copy it can reach, so the copy that saves you is one that is unplugged, or in cloud storage that keeps old versions it cannot delete (for example S3 with Object Lock). WinHealth can see that a backup is set up, not that the copy is out of reach or restores.'
    if ($Ctx.Note) { $detail += ' ' + $Ctx.Note }
    $items = @($found.ToArray())
    if ($oneDrive) { $items += [pscustomobject]@{ Backup = 'OneDrive folder backup'; Where = 'OneDrive (a synced copy, not a backup)'; LastActivity = 'continuous' } }

    if ($found.Count -eq 0) {
        $status = 'Problem'; $value = 'No backup found'
        if ($oneDrive) { $status = 'Warn'; $value = 'Only OneDrive sync' }
        Add-Result 'ransom.backup' $cat 'Backup that ransomware cannot reach' $status $value -Items $items -Detail $detail `
            -Advice 'Set up a backup with a copy that ransomware cannot reach: an external drive you unplug after each backup (File History or another app), or a cloud backup with versioning it cannot delete. OneDrive syncs encrypted files too; its 30-day restore needs Microsoft 365. After setting it up, restore a few files to prove it works.'
        return
    }
    $status = 'Info'; $advice = 'Every few months, restore a few files to prove the backup works, and check that the copy is unplugged or can''t be deleted from this PC.'
    if ($stale) {
        $status = 'Warn'
        $advice = 'A backup has not run in over 14 days. Plug in the backup drive or check the backup app, then let it finish. ' + $advice
    }
    Add-Result 'ransom.backup' $cat 'Backup that ransomware cannot reach' $status `
        ('Found: {0}' -f (($found | ForEach-Object Backup) -join ', ')) -Items $items -Detail $detail -Advice $advice
}

function Test-RansomDefender {
    $cat = $RansomCategory
    $mp = $null; $pref = $null
    try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
    try { $pref = Get-MpPreference -ErrorAction Stop } catch { Write-Verbose $_.Exception.Message }
    if (-not $mp -or $mp.AMRunningMode -eq 'Not running' -or -not $pref) {
        Add-Result 'ransom.cfa' $cat 'Controlled folder access' Skipped 'Defender is not the active antivirus'
        Add-Result 'ransom.asr' $cat 'Defender ransomware rule' Skipped 'Defender is not the active antivirus'
        return
    }

    # Controlled folder access: 0 off, 1 block, 2 audit, 3 block disk changes only, 4 audit disk changes only.
    $mode = [int]$pref.EnableControlledFolderAccess
    $custom = @($pref.ControlledFolderAccessProtectedFolders | Where-Object { $_ })
    $allowed = @($pref.ControlledFolderAccessAllowedApplications | Where-Object { $_ }).Count
    $sysDrive = $env:SystemDrive; if (-not $sysDrive) { $sysDrive = 'C:' }
    $skip = '^(Windows|Program Files|Program Files \(x86\)|ProgramData|Users|PerfLogs|Recovery|System Volume Information|\$.*|Intel|AMD|NVIDIA|Drivers|OneDriveTemp|XboxGames|inetpub|ESD|MSOCache|Config\.Msi|Documents and Settings)$'
    $uncovered = @(Get-ChildItem -LiteralPath "$sysDrive\" -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notmatch $skip -and -not ($_.Attributes -band [IO.FileAttributes]::System) } |
            Where-Object { $p = $_.FullName.TrimEnd('\'); -not ($custom | Where-Object { $p -like ($_.TrimEnd('\') + '*') }) } |
            ForEach-Object FullName)
    $items = @($custom | ForEach-Object { [pscustomobject]@{ Folder = $_; Protected = 'Yes (added)' } }) +
        @($uncovered | ForEach-Object { [pscustomobject]@{ Folder = $_; Protected = 'No' } })
    $detail = 'Stops apps Defender does not trust from changing files in protected folders. Documents, Pictures, Videos, Music, Desktop and Favorites are protected by default. {0} custom folder(s), {1} allowed app(s).' -f $custom.Count, $allowed
    switch ($mode) {
        1 {
            $status = 'OK'; $advice = ''
            if ($uncovered.Count -gt 0) {
                $status = 'Info'
                $advice = 'Folders at the top of {0} marked No are not protected. To protect one, Windows Security > Virus & threat protection > Ransomware protection > Protected folders > Add. Allow any dev tools it then blocks under "Allow an app through Controlled folder access".' -f $sysDrive
            }
            Add-Result 'ransom.cfa' $cat 'Controlled folder access' $status 'On (blocking)' -Items $items -Detail $detail -Advice $advice
        }
        { $_ -in 2, 4 } {
            Add-Result 'ransom.cfa' $cat 'Controlled folder access' Warn 'Audit only' -Items $items -Detail $detail `
                -Advice 'Audit mode only logs. Windows Security > Virus & threat protection > Ransomware protection > Controlled folder access: On.'
        }
        3 {
            Add-Result 'ransom.cfa' $cat 'Controlled folder access' Warn 'Blocks disk changes only' -Items $items -Detail $detail `
                -Advice 'Folders are not protected in this mode. Windows Security > Virus & threat protection > Ransomware protection > Controlled folder access: On.'
        }
        default {
            Add-Result 'ransom.cfa' $cat 'Controlled folder access' Warn 'Off' -Items $items -Detail $detail `
                -Advice 'Windows Security > Virus & threat protection > Ransomware protection > Controlled folder access: On. Then allow any trusted app it blocks (it shows a notification).'
        }
    }

    # The ASR ransomware rule, which needs cloud-delivered protection to work.
    $ruleId = 'c1db55ab-c21a-4637-bb3f-a12568109d35'
    $ids = @($pref.AttackSurfaceReductionRules_Ids | ForEach-Object { ([string]$_).ToLower() })
    $acts = @($pref.AttackSurfaceReductionRules_Actions)
    $rule = 'Off'
    $i = [array]::IndexOf($ids, $ruleId)
    if ($i -ge 0 -and $i -lt $acts.Count) { $rule = switch ([int]$acts[$i]) { 1 { 'Block' } 2 { 'Audit' } 6 { 'Warn' } default { 'Off' } } }
    $cloudOff = ($pref.MAPSReporting -eq 0)
    $detail = 'Use advanced protection against ransomware: blocks unknown programs that look like ransomware, using cloud-delivered protection to judge them.'
    if ($rule -eq 'Block' -and -not $cloudOff) {
        Add-Result 'ransom.asr' $cat 'Defender ransomware rule' OK 'Block' -Detail $detail
    }
    elseif ($rule -eq 'Block') {
        Add-Result 'ransom.asr' $cat 'Defender ransomware rule' Problem 'Block, but cloud protection is off' -Detail $detail `
            -Advice 'The rule cannot judge programs without the cloud. Windows Security > Virus & threat protection > Manage settings > Cloud-delivered protection: On.'
    }
    else {
        Add-Result 'ransom.asr' $cat 'Defender ransomware rule' Warn $rule -Detail $detail `
            -Advice ('From an admin PowerShell: Add-MpPreference -AttackSurfaceReductionRules_Ids {0} -AttackSurfaceReductionRules_Actions Enabled. It can block your own unsigned programs; undo with the same line and Disabled. Cloud-delivered protection must be on.' -f $ruleId)
    }
}

# One line per ransomware-relevant result, reusing rows the other checks already wrote.
function Test-RansomSummary {
    $parts = [ordered]@{
        'ransom.backup'        = 'Backup it cannot reach'
        'ransom.cfa'           = 'Protected folders'
        'ransom.asr'           = 'Ransomware rule'
        'hardening.cloud'      = 'Cloud-delivered protection'
        'hardening.tamper'     = 'Tamper Protection'
        'security.realtime'    = 'Real-time protection'
        'hardening.sac'        = 'Smart App Control'
        'hardening.dailyadmin' = 'Daily account is not an admin'
        'hardening.rdp'        = 'Remote Desktop off'
        'updates.last'         = 'Windows updates current'
    }
    $items = @(); $good = 0; $known = 0
    foreach ($id in $parts.Keys) {
        $r = $script:Results | Where-Object { $_.id -eq $id } | Select-Object -First 1
        if (-not $r) { continue }
        $items += [pscustomobject]@{ Step = $parts[$id]; Status = $r.status; Value = $r.value; Check = $r.check }
        if ($r.status -in 'Skipped', 'Error') { continue }
        $known++
        if ($r.status -in 'OK', 'Info') { $good++ }
    }
    $items += [pscustomobject]@{ Step = 'Microsoft account uses a passkey or two-step sign-in'; Status = 'Check by hand'; Value = 'account.microsoft.com > Security'; Check = '' }
    Add-Result 'ransom.summary' $RansomCategory 'Ransomware readiness' Info ('{0} of {1} checks look good' -f $good, $known) -Items $items `
        -Detail 'Each line points to a check in this report, so fix it there. The backup matters most: the other steps make an attack less likely, the backup decides whether you lose files.'
}

function Test-Ransomware {
    $ctx = Get-ConsoleUserContext
    Test-RansomDefender
    Test-RansomBackup $ctx
    Test-RansomSummary
}

# ---------------------------------------------------------------------------
# Vulnerabilities (online, only with -VulnScan). Read-only: it downloads public
# data from Microsoft (MSRC) and NIST (NVD) and compares it with what is installed.
# Nothing is sent about this PC except app names and versions in the NVD queries.
# ---------------------------------------------------------------------------

$VulnCategory = 'Vulnerabilities'

# Compares two version strings part by part (numbers as numbers). Returns -1, 0 or 1.
function Compare-LooseVersion([string]$A, [string]$B) {
    $pa = @($A -split '[.\-_+ ]' | Where-Object { $_ -ne '' })
    $pb = @($B -split '[.\-_+ ]' | Where-Object { $_ -ne '' })
    $n = [math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = '0'; if ($i -lt $pa.Count) { $x = $pa[$i] }
        $y = '0'; if ($i -lt $pb.Count) { $y = $pb[$i] }
        if ($x -match '^\d{1,27}$' -and $y -match '^\d{1,27}$') {
            $c = ([decimal]$x).CompareTo([decimal]$y)
        }
        else {
            $c = [string]::Compare($x, $y, [StringComparison]::OrdinalIgnoreCase)
        }
        if ($c -ne 0) { return [math]::Sign($c) }
    }
    return 0
}

function Invoke-VulnWeb([string]$Uri, [hashtable]$Headers = @{}) {
    # One retry after 30 seconds on rate limiting or a server error.
    for ($try = 1; $try -le 2; $try++) {
        try {
            return Invoke-RestMethod -Uri $Uri -Headers $Headers -TimeoutSec 120 -UseBasicParsing -ErrorAction Stop
        }
        catch {
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch { Write-Verbose $_.Exception.Message }
            if ($try -eq 1 -and ($code -in 403, 429, 500, 502, 503, 504)) { Start-Sleep -Seconds 30; continue }
            throw
        }
    }
}

# ---- Windows: compare this build with Microsoft's monthly security updates ----

function Test-VulnWindows {
    $cat = $VulnCategory
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $build = [int]$cv.CurrentBuild
    $mine = [version]('10.0.{0}.{1}' -f $build, $cv.UBR)
    $major = '10'; if ($build -ge 22000) { $major = '11' }
    $archRaw = $env:PROCESSOR_ARCHITEW6432; if (-not $archRaw) { $archRaw = $env:PROCESSOR_ARCHITECTURE }
    $arch = 'x64'; if ($archRaw -eq 'ARM64') { $arch = 'ARM64' }
    $product = 'Windows {0} Version {1} for {2}-based Systems' -f $major, $cv.DisplayVersion, $arch

    $json = @{ Accept = 'application/json' }
    $index = Invoke-VulnWeb 'https://api.msrc.microsoft.com/cvrf/v3.0/updates' $json
    $months = @($index.value | Where-Object { $_.ID -match '^\d{4}-[A-Za-z]{3}$' } |
        Sort-Object { [datetime]$_.InitialReleaseDate } -Descending | Select-Object -First $WindowsMonths)
    if ($months.Count -eq 0) { throw 'The Microsoft security update list came back empty.' }

    $missing = @{}
    $latestFix = $null; $latestKb = ''; $listedInLatest = $false
    foreach ($m in $months) {
        Write-Host ("    Reading Microsoft security update {0}..." -f $m.ID)
        $doc = Invoke-VulnWeb $m.CvrfUrl $json
        $pids = @($doc.ProductTree.FullProductName | Where-Object { $_.Value -eq $product } | ForEach-Object { [string]$_.ProductID })
        if ($m -eq $months[0]) { $listedInLatest = ($pids.Count -gt 0) }
        if ($pids.Count -eq 0) { continue }

        foreach ($v in @($doc.Vulnerability)) {
            $rems = @($v.Remediations | Where-Object {
                    [int]$_.Type -eq 2 -and @(@($_.ProductID) | Where-Object { $pids -contains [string]$_ }).Count -gt 0 })
            if ($rems.Count -eq 0) { continue }
            $fix = $null; $kb = ''
            foreach ($r in $rems) {
                foreach ($fb in @($r.FixedBuild)) {
                    $fbv = $null
                    if ([string]$fb -match '^\d+\.\d+\.(\d+)\.\d+$' -and [int]$Matches[1] -eq $build) { $fbv = [version][string]$fb }
                    if ($fbv -and (-not $fix -or $fbv -gt $fix)) { $fix = $fbv; $kb = [string]$r.Description.Value }
                }
            }
            if (-not $fix) { continue }
            if ($m -eq $months[0] -and (-not $latestFix -or $fix -gt $latestFix)) { $latestFix = $fix; $latestKb = $kb }
            if ($fix -le $mine -or $missing.ContainsKey($v.CVE)) { continue }

            $threats = @($v.Threats | Where-Object { @(@($_.ProductID) | Where-Object { $pids -contains [string]$_ }).Count -gt 0 -or -not $_.ProductID })
            $sev = ($threats | Where-Object { [int]$_.Type -eq 3 } | Select-Object -First 1).Description.Value
            $exp = ($threats | Where-Object { [int]$_.Type -eq 1 } | Select-Object -First 1).Description.Value
            $score = (@($v.CVSSScoreSets | Where-Object { @(@($_.ProductID) | Where-Object { $pids -contains [string]$_ }).Count -gt 0 }) | Select-Object -First 1).BaseScore
            $missing[$v.CVE] = [pscustomobject]@{
                CVE       = $v.CVE
                Title     = $v.Title.Value
                Severity  = [string]$sev
                CVSS      = $(if ($score) { [string]$score } else { '' })
                Exploited = $(if ($exp -match 'Exploited:Yes') { 'Yes' } else { 'No' })
                Month     = $m.ID
                FixedIn   = [string]$fix
                KB        = $(if ($kb) { 'KB' + $kb } else { '' })
            }
        }
    }

    if (-not $listedInLatest) {
        Add-Result 'vulns.windows' $cat 'Windows security updates' Warn ('{0} not in the {1} update' -f $product, $months[0].ID) `
            -Detail ('Your build: {0}. Microsoft''s latest monthly security update does not list this Windows version.' -f $mine) `
            -Advice 'This version may be past end of support, so it no longer gets security fixes. Check Settings > Windows Update for a feature update (for example to the newest 2xH2), or look up the version on Microsoft''s Windows release health page.'
        return
    }

    $rank = @{ Critical = 0; Important = 1; Moderate = 2; Low = 3 }
    $rows = @($missing.Values | Sort-Object @{ Expression = { if ($_.Exploited -eq 'Yes') { 0 } else { 1 } } },
        @{ Expression = { $r = $rank[$_.Severity]; if ($null -eq $r) { 9 } else { $r } } }, CVE)
    if ($rows.Count -eq 0) {
        Add-Result 'vulns.windows' $cat 'Windows security updates' OK ('Up to date with the {0} security update' -f $months[0].ID) `
            -Detail ('Your build {0} is at or above every fixed build for {1} in the last {2} monthly updates.' -f $mine, $product, $months.Count)
        return
    }
    $exploited = @($rows | Where-Object Exploited -eq 'Yes').Count
    $critical = @($rows | Where-Object Severity -eq 'Critical').Count
    $status = 'Warn'; if ($exploited -gt 0 -or $critical -gt 0) { $status = 'Problem' }
    $value = '{0} fixed in updates not installed' -f $rows.Count
    if ($exploited -gt 0) { $value += (', {0} exploited in the wild' -f $exploited) }
    Add-Result 'vulns.windows' $cat 'Windows security updates' $status $value -Items $rows `
        -Detail ('Your build: {0} ({1}). Latest fixed build in the {2} update: {3}{4}. Only Windows itself is covered here, not Office or other Microsoft apps.' -f
            $mine, $product, $months[0].ID, $latestFix, $(if ($latestKb) { " (KB$latestKb)" } else { '' })) `
        -Advice 'Install the latest cumulative update: Settings > Windows Update > Check for updates, then restart. Each cumulative update includes every earlier fix, so the newest one covers this whole list.'
}

# ---- Apps: outdated winget packages looked up in NVD ----

# winget ids that map to a known NVD product. Anything not listed here is matched by
# name, which is flagged in the report as a fuzzy match that needs checking.
$KnownCpe = @{
    'Google.Chrome'                  = 'google:chrome'
    'Mozilla.Firefox'                = 'mozilla:firefox'
    'Mozilla.Firefox.ESR'            = 'mozilla:firefox_esr'
    'Mozilla.Thunderbird'            = 'mozilla:thunderbird'
    'Microsoft.Edge'                 = 'microsoft:edge_chromium'
    'Microsoft.VisualStudioCode'     = 'microsoft:visual_studio_code'
    '7zip.7zip'                      = '7-zip:7-zip'
    'VideoLAN.VLC'                   = 'videolan:vlc_media_player'
    'Notepad++.Notepad++'            = 'notepad-plus-plus:notepad\+\+'
    'WiresharkFoundation.Wireshark'  = 'wireshark:wireshark'
    'WinSCP.WinSCP'                  = 'winscp:winscp'
    'PuTTY.PuTTY'                    = 'putty:putty'
    'RARLab.WinRAR'                  = 'rarlab:winrar'
    'TeamViewer.TeamViewer'          = 'teamviewer:teamviewer'
    'AnyDesk.AnyDesk'                = 'anydesk:anydesk'
    'Git.Git'                        = 'git-scm:git'
    'OpenJS.NodeJS'                  = 'nodejs:node.js'
    'OpenJS.NodeJS.LTS'              = 'nodejs:node.js'
    'Docker.DockerDesktop'           = 'docker:desktop'
    'KeePassXCTeam.KeePassXC'        = 'keepassxc:keepassxc'
    'DominikReichl.KeePass'          = 'keepass:keepass'
    'GIMP.GIMP'                      = 'gimp:gimp'
    'Audacity.Audacity'              = 'audacityteam:audacity'
    'OBSProject.OBSStudio'           = 'obsproject:obs_studio'
}

function Get-OutdatedApp {
    # Prefer the WinGet PowerShell module when it is installed: it gives full ids.
    if (Get-Command Get-WinGetPackage -ErrorAction SilentlyContinue) {
        return @(Get-WinGetPackage -ErrorAction Stop | Where-Object { $_.IsUpdateAvailable } | ForEach-Object {
                [pscustomobject]@{ Name = $_.Name; Id = $_.Id; Version = [string]$_.InstalledVersion
                    Available = [string](@($_.AvailableVersions)[0]); Source = [string]$_.Source }
            })
    }
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $null }

    $oldEnc = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        $lines = @(winget upgrade --include-unknown --accept-source-agreements --disable-interactivity 2>$null)
    }
    finally { [Console]::OutputEncoding = $oldEnc }
    return @(ConvertFrom-WingetTable $lines)
}

# Parses winget's fixed-width table (Name, Id, Version, Available, Source).
function ConvertFrom-WingetTable([string[]]$Lines) {
    $Lines = @($Lines | ForEach-Object { ($_ -split "`r")[-1] })   # drop progress spinner output
    $dash = -1
    for ($i = 1; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match '^-{10,}\s*$') { $dash = $i; break } }
    if ($dash -lt 1) { return @() }
    $header = $Lines[$dash - 1]
    $starts = @([regex]::Matches($header, '\S+') | ForEach-Object { $_.Index })
    if ($starts.Count -lt 5) { throw 'Could not read the winget table header. Installing the Microsoft.WinGet.Client PowerShell module avoids this.' }
    $rows = @()
    for ($i = $dash + 1; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if ($l -match '^\s*$' -or $l -match '^\d+ \S+.*(upgrade|available)' -or $l.Length -lt $starts[3]) { if ($l -match '^\s*$') { break } else { continue } }
        # Name can contain spaces, so it is cut by column position. The other columns never
        # do (apart from a leading "<" or ">"), so they are split on spaces, which survives
        # rows that are wider than the header.
        if ($l.Length -le $starts[1]) { continue }
        $name = $l.Substring(0, $starts[1]).Trim()
        $rest = @(($l.Substring($starts[1]) -replace '([<>])\s+', '$1') -split '\s+' | Where-Object { $_ })
        if ($rest.Count -lt 3) { continue }
        $rows += [pscustomobject]@{
            Name = $name; Id = $rest[0]; Version = $rest[1]; Available = $rest[2]
            Source = $(if ($rest.Count -ge 4) { $rest[3] } else { '' })
        }
    }
    return $rows
}

function Get-AppToken([string]$Text) {
    $t = $Text.ToLower() -replace '\(.*?\)', ' ' -replace '\b(x64|x86|arm64|64-bit|32-bit|bit|for windows|windows|desktop|app|the|setup|installer)\b', ' '
    $t = $t -replace '\b\d+(\.\d+)*\b', ' ' -replace '[^a-z0-9+]+', ' '
    return @($t -split ' ' | Where-Object { $_.Length -ge 2 } | Select-Object -Unique)
}

function Find-NvdProduct($App, [hashtable]$Headers) {
    # Name search in the NVD product dictionary. Returns the best candidate, or $null.
    $tokens = @(Get-AppToken $App.Name)
    if ($tokens.Count -eq 0) { return $null }
    $query = ($tokens | Select-Object -First 3) -join ' '
    $url = 'https://services.nvd.nist.gov/rest/json/cpes/2.0?resultsPerPage=200&keywordSearch=' + [uri]::EscapeDataString($query)
    $res = Invoke-VulnWeb $url $Headers
    Start-Sleep -Milliseconds $script:NvdDelayMs

    $publisher = @(); if ($App.Id -match '^([^.]+)\.') { $publisher = @(Get-AppToken ($Matches[1] -creplace '([a-z])([A-Z])', '$1 $2')) }
    $best = $null; $bestScore = 0
    $seen = @{}
    foreach ($p in @($res.products)) {
        if ($p.cpe.deprecated) { continue }
        $parts = ([string]$p.cpe.cpeName) -split '(?<!\\):'
        if ($parts.Count -lt 6 -or $parts[2] -ne 'a') { continue }
        $key = $parts[3] + ':' + $parts[4]
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $prodTok = @(($parts[4] -replace '\\', '') -split '[_\-]' | Where-Object { $_ })
        $vendTok = @(($parts[3] -replace '\\', '') -split '[_\-]' | Where-Object { $_ })
        if ($prodTok.Count -eq 0) { continue }
        $hit = @($prodTok | Where-Object { $tokens -contains $_ }).Count
        $overlap = $hit / $prodTok.Count
        $vendorHit = @($vendTok | Where-Object { ($tokens + $publisher) -contains $_ }).Count -gt 0
        if ($overlap -lt 0.5 -or (-not $vendorHit -and $overlap -lt 1)) { continue }
        $score = $overlap + $(if ($vendorHit) { 0.5 } else { 0 }) + ($hit / [math]::Max($tokens.Count, 1)) * 0.25
        if ($score -gt $bestScore) {
            $title = ($p.cpe.titles | Where-Object { $_.lang -eq 'en' } | Select-Object -First 1).title
            $best = [pscustomobject]@{ Cpe = $key; Title = ($title -replace '\s+\S*\d[\d.]*\S*\s*$', ''); Confidence = $(if ($overlap -eq 1 -and $vendorHit) { 'likely' } else { 'weak' }) }
            $bestScore = $score
        }
    }
    return $best
}

# True when the installed version falls inside one NVD match criterion.
function Test-CpeMatch($Match, [string]$VendorProduct, [string]$Version) {
    $parts = ([string]$Match.criteria) -split '(?<!\\):'
    if ($parts.Count -lt 6 -or ($parts[3] + ':' + $parts[4]) -ne $VendorProduct) { return $false }
    $cv = $parts[5]
    $ranged = $Match.versionStartIncluding -or $Match.versionStartExcluding -or $Match.versionEndIncluding -or $Match.versionEndExcluding
    if (-not $ranged) {
        if ($cv -eq '*' ) { return $true }
        if ($cv -eq '-') { return $false }
        return ((Compare-LooseVersion ($cv -replace '\\', '') $Version) -eq 0)
    }
    if ($Match.versionStartIncluding -and (Compare-LooseVersion $Version $Match.versionStartIncluding) -lt 0) { return $false }
    if ($Match.versionStartExcluding -and (Compare-LooseVersion $Version $Match.versionStartExcluding) -le 0) { return $false }
    if ($Match.versionEndIncluding -and (Compare-LooseVersion $Version $Match.versionEndIncluding) -gt 0) { return $false }
    if ($Match.versionEndExcluding -and (Compare-LooseVersion $Version $Match.versionEndExcluding) -ge 0) { return $false }
    return $true
}

function Get-NvdCve([string]$VendorProduct, [string]$Version, [hashtable]$Headers) {
    $base = 'https://services.nvd.nist.gov/rest/json/cves/2.0?noRejected&resultsPerPage=2000&virtualMatchString=' +
        [uri]::EscapeDataString("cpe:2.3:a:$VendorProduct")
    $v = [uri]::EscapeDataString($Version)
    $url = "$base&versionStart=$v&versionStartType=including&versionEnd=$v&versionEndType=including"
    try { $res = Invoke-VulnWeb $url $Headers }
    catch {
        # If NVD refuses the version-range form, ask with the version inside the match string.
        $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { Write-Verbose $_.Exception.Message }
        if ($code -notin 400, 404) { throw }
        Start-Sleep -Milliseconds $script:NvdDelayMs
        $res = Invoke-VulnWeb ('https://services.nvd.nist.gov/rest/json/cves/2.0?noRejected&resultsPerPage=2000&virtualMatchString=' +
            [uri]::EscapeDataString("cpe:2.3:a:$VendorProduct`:$Version")) $Headers
    }
    Start-Sleep -Milliseconds $script:NvdDelayMs

    $rows = @()
    foreach ($item in @($res.vulnerabilities)) {
        $c = $item.cve
        # Check the version ranges ourselves, so a loose server-side match can't add false hits.
        $hit = $false; $fixed = ''
        foreach ($cfg in @($c.configurations)) {
            foreach ($node in @($cfg.nodes)) {
                foreach ($m in @($node.cpeMatch)) {
                    if ($m.vulnerable -and (Test-CpeMatch $m $VendorProduct $Version)) {
                        $hit = $true
                        if ($m.versionEndExcluding) { $fixed = [string]$m.versionEndExcluding }
                    }
                }
            }
        }
        if (-not $hit) { continue }
        $met = $null
        foreach ($k in 'cvssMetricV40', 'cvssMetricV31', 'cvssMetricV30', 'cvssMetricV2') {
            if ($c.metrics.$k) { $met = @($c.metrics.$k)[0]; break }
        }
        $sev = ''; $score = ''
        if ($met) {
            $score = [string]$met.cvssData.baseScore
            $sev = [string]$met.cvssData.baseSeverity; if (-not $sev) { $sev = [string]$met.baseSeverity }
        }
        $desc = [string](@($c.descriptions | Where-Object { $_.lang -eq 'en' })[0].value)
        if ($desc.Length -gt 180) { $desc = $desc.Substring(0, 177) + '...' }
        $rows += [pscustomobject]@{
            CVE       = $c.id
            Severity  = $sev
            CVSS      = $score
            Exploited = $(if ($c.cisaExploitAdd) { 'Yes (CISA KEV)' } else { 'No' })
            FixedIn   = $fixed
            Published = ([string]$c.published).Substring(0, [math]::Min(10, ([string]$c.published).Length))
            Summary   = $desc
        }
    }
    return $rows
}

# Finds the NVD API key: Bitwarden first, then -NvdApiKey, then $env:NVD_API_KEY.
# The key is returned to the caller only; it is never printed or written to the report.
function Get-NvdApiKey {
    if ($NvdApiKey) {
        Write-Warning 'Using -NvdApiKey. The key is now in your PowerShell history; store it in Bitwarden instead (see -NvdItemName).'
        return $NvdApiKey
    }

    $key = Get-BitwardenSecret $NvdItemName
    if ($key) { return $key }

    if ($env:NVD_API_KEY) {
        Write-Warning 'Using the NVD_API_KEY environment variable. Other programs you run can read it; Bitwarden is safer.'
        return $env:NVD_API_KEY
    }
    Write-Host '    No NVD API key found, so app lookups run at the slower public rate.' -ForegroundColor DarkYellow
    return $null
}

function Get-BitwardenSecret([string]$ItemName) {
    if (-not (Get-Command bw -ErrorAction SilentlyContinue)) {
        Write-Host '    Bitwarden CLI (bw) not found; skipping the Bitwarden key lookup.' -ForegroundColor DarkYellow
        return $null
    }

    $state = $null
    try { $state = ((& bw status 2>$null) -join '' | ConvertFrom-Json).status } catch { Write-Verbose $_.Exception.Message }
    if ($state -eq 'unauthenticated') {
        Write-Host '    Bitwarden: not logged in. Run "bw login" once, then run WinHealth again.' -ForegroundColor DarkYellow
        return $null
    }

    $weUnlocked = $false
    $hadSession = [bool]$env:BW_SESSION
    if ($state -ne 'unlocked') {
        $canAsk = [Environment]::UserInteractive -and -not ([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-NonI' })
        if (-not $canAsk) {
            Write-Host '    Bitwarden vault is locked and this window is non-interactive; continuing without an NVD key.' -ForegroundColor DarkYellow
            return $null
        }
        $answer = Read-Host '    Bitwarden vault is locked. Unlock it to read the NVD API key? [Y/n]'
        if ($answer -match '^\s*n') {
            Write-Host '    Continuing without an NVD key.' -ForegroundColor DarkYellow
            return $null
        }
        # bw asks for the master password itself; --raw prints only the session token.
        $token = (& bw unlock --raw) -join ''
        if ($LASTEXITCODE -ne 0 -or -not $token) {
            Write-Host '    Bitwarden unlock failed; continuing without an NVD key.' -ForegroundColor DarkYellow
            return $null
        }
        $env:BW_SESSION = $token    # this PowerShell process only
        Remove-Variable token
        $weUnlocked = $true
    }

    try {
        # stdout only, so a warning bw prints on stderr can never end up in the key.
        $secret = (& bw get password $ItemName 2>$null)
        if ($LASTEXITCODE -ne 0) {
            Write-Host ('    Bitwarden: could not read the password of "{0}". Check that exactly one item has that name (bw list items --search "{0}" | ConvertFrom-Json | Select-Object name), or run "bw sync" if you added it on another device.' -f $ItemName) -ForegroundColor DarkYellow
            return $null
        }
        $secret = ($secret -join '').Trim()
        if (-not $secret) { return $null }
        Write-Host ('    NVD API key read from Bitwarden item "{0}".' -f $ItemName)
        return $secret
    }
    finally {
        if ($weUnlocked) {
            # Put the vault back the way we found it.
            & bw lock 2>$null | Out-Null
            if (-not $hadSession) { Remove-Item Env:\BW_SESSION -ErrorAction SilentlyContinue }
        }
    }
}

function Test-VulnApp {
    $cat = $VulnCategory
    $apps = Get-OutdatedApp
    if ($null -eq $apps) {
        Add-Result 'vulns.apps' $cat 'Outdated apps' Skipped 'winget not found' `
            -Advice 'Install "App Installer" from the Microsoft Store to get winget.'
        return
    }
    $apps = @($apps | Where-Object { $_.Version -and $_.Version -notmatch 'unknown' })
    if ($apps.Count -eq 0) {
        Add-Result 'vulns.apps' $cat 'Outdated apps' OK 'None that winget knows about' `
            -Detail 'Only apps that winget can see are checked. Apps with their own updaters (or none) may not show up.'
        return
    }

    $headers = @{}
    $key = $script:NvdKey
    if ($key) { $headers['apiKey'] = $key; $script:NvdDelayMs = 700 } else { $script:NvdDelayMs = 6500 }
    $todo = @($apps | Select-Object -First $MaxApps)
    $secs = [math]::Ceiling($todo.Count * 2 * $script:NvdDelayMs / 1000)
    Write-Host ("    {0} outdated app(s). NVD lookups take about {1} seconds{2}." -f $todo.Count, $secs, $(if (-not $key) { ' (an NVD API key makes this ~10x faster)' } else { '' }))

    $summary = @()
    $n = 0
    foreach ($app in $todo) {
        $n++
        Write-Host ("    [{0}/{1}] {2}" -f $n, $todo.Count, $app.Name)
        $ver = ''; if ($app.Version -match '\d+(\.\d+)*') { $ver = $Matches[0] }
        $ell = [string][char]0x2026   # winget cuts long ids with an ellipsis
        $cut = $app.Id.EndsWith($ell)
        $id = $app.Id.TrimEnd([char]0x2026)
        $rid = 'vulns.app.' + (($id -replace '[^\w.]', '').ToLower())
        $upgrade = $(if (-not $cut) { "Update it: winget upgrade --id $($app.Id) --exact (or from the app's own update menu)." } else { 'Update it from the app''s own update menu or with winget upgrade.' })

        $cpe = $null; $how = ''
        $known = $KnownCpe.Keys | Where-Object { $_ -eq $app.Id -or ($cut -and $_.StartsWith($id)) } | Select-Object -First 1
        try {
            if ($known) { $cpe = [pscustomobject]@{ Cpe = $KnownCpe[$known]; Title = ''; Confidence = 'known' }; $how = 'known' }
            elseif ($ver) { $cpe = Find-NvdProduct $app $headers; if ($cpe) { $how = 'fuzzy' } }

            if (-not $ver -or -not $cpe) {
                $summary += [pscustomobject]@{ App = $app.Name; Installed = $app.Version; Available = $app.Available; NvdProduct = ''; Match = 'No match'; CVEs = '' }
                continue
            }
            $cves = @(Get-NvdCve $cpe.Cpe $ver $headers)
        }
        catch {
            Add-Result $rid $cat ("{0} {1}" -f $app.Name, $app.Version) Error 'NVD lookup failed' -Detail $_.Exception.Message -Advice $upgrade
            continue
        }

        $hi = @($cves | Where-Object { $_.Severity -in 'CRITICAL', 'HIGH' }).Count
        $kev = @($cves | Where-Object { $_.Exploited -ne 'No' }).Count
        $summary += [pscustomobject]@{ App = $app.Name; Installed = $app.Version; Available = $app.Available; NvdProduct = $cpe.Cpe
            Match = $(if ($how -eq 'known') { 'Known' } else { "Fuzzy ($($cpe.Confidence))" }); CVEs = [string]$cves.Count }
        $sorted = @($cves | Sort-Object @{ Expression = { if ($_.Exploited -ne 'No') { 0 } else { 1 } } }, @{ Expression = { [double]('0' + $_.CVSS) }; Descending = $true })
        $value = '{0} known CVE(s) for {1}' -f $cves.Count, $ver
        if ($kev -gt 0) { $value += (', {0} exploited in the wild' -f $kev) }

        if ($how -eq 'known') {
            if ($cves.Count -eq 0) { continue }   # Listed in the summary row; nothing more to say.
            $status = 'Warn'; if ($hi -gt 0 -or $kev -gt 0) { $status = 'Problem' }
            Add-Result $rid $cat ("{0} {1}" -f $app.Name, $app.Version) $status $value -Items $sorted `
                -Detail ('NVD product {0} (from WinHealth''s list of known apps). Newer version available: {1}.' -f $cpe.Cpe, $app.Available) `
                -Advice $upgrade
        }
        else {
            # Fuzzy: always flagged, even with no CVEs, so a wrong match is visible.
            $nvdSearch = 'https://nvd.nist.gov/products/cpe/search/results?namingFormat=2.3&keyword=' + [uri]::EscapeDataString((($cpe.Cpe -replace '\\', '') -replace ':', ' '))
            $guide = @(
                ('This app was matched to NVD product "{0}"{1} by name only, so the match may be wrong.' -f $cpe.Cpe, $(if ($cpe.Title) { " ($($cpe.Title))" } else { '' })),
                'To check it:',
                ('1. Open {0} and confirm the vendor and product are the app you have (compare with the publisher under Settings > Apps > Installed apps).' -f $nvdSearch),
                ('2. Open the top CVE (https://nvd.nist.gov/vuln/detail/<CVE id>) and check that "Known Affected Software Configurations" names this product and a version range that includes {0}.' -f $ver),
                '3. Cross-check the vendor''s own security advisories or release notes for the version you have.',
                'If the product is wrong, ignore these CVEs. Either way, updating removes the question.'
            ) -join ' '
            $status = 'Info'
            if ($cves.Count -gt 0) { $status = 'Warn' }
            Add-Result $rid $cat ("{0} {1}" -f $app.Name, $app.Version) $status ('Unconfirmed match: ' + $value) -Items $sorted `
                -Detail $guide -Advice $upgrade
        }
    }

    $skipped = $apps.Count - $todo.Count
    Add-Result 'vulns.apps' $cat 'Outdated apps (winget)' Info ('{0} outdated, {1} looked up' -f $apps.Count, $todo.Count) -Items $summary `
        -Detail ('"Known" means the app is on WinHealth''s built-in list of NVD product names. "Fuzzy" means it was matched by name and has its own row with steps to confirm it. "No match" means NVD has no product that clearly fits; that is not the same as "no vulnerabilities".{0}' -f
            $(if ($skipped -gt 0) { " $skipped app(s) were not looked up; raise -MaxApps to include them." } else { '' })) `
        -Advice 'Updating everything at once: winget upgrade --all (review the list first).'
}

# ---- Drivers: every kernel driver hashed and compared with LOLDrivers ----

# Parses the LOLDrivers CSV into a SHA-256 lookup and a set of listed file names.
function ConvertFrom-LolDriverCsv([string]$Text) {
    $byHash = @{}; $names = @{}
    foreach ($row in @($Text | ConvertFrom-Csv)) {
        $entry = [pscustomobject]@{ Id = $row.Id; Category = $row.Category; Tags = $row.Tags }
        foreach ($h in @($row.KnownVulnerableSamples_SHA256 -split '[,\s]+')) {
            if ($h -match '^[0-9a-fA-F]{64}$') { $byHash[$h.ToLowerInvariant()] = $entry }
        }
        foreach ($t in @($row.Tags -split '[,;\s]+')) {
            $t = $t.Trim("[]'`" ").ToLowerInvariant()
            if ($t -like '*.sys') { $names[$t] = $entry }
        }
    }
    return [pscustomobject]@{ ByHash = $byHash; Names = $names }
}

function Get-LolDriverList {
    $sources = 'https://www.loldrivers.io/api/drivers.csv',
        'https://raw.githubusercontent.com/magicsword-io/LOLDrivers/main/loldrivers.io/content/api/drivers.csv'
    $lastError = $null
    foreach ($uri in $sources) {
        try {
            $text = Invoke-VulnWeb $uri
            if ($text -is [byte[]]) { $text = [Text.Encoding]::UTF8.GetString($text) }
            $list = ConvertFrom-LolDriverCsv ([string]$text)
            if ($list.ByHash.Count -gt 100) { return $list }
            $lastError = "$uri returned only $($list.ByHash.Count) hashes"
        }
        catch { $lastError = "${uri}: $($_.Exception.Message)" }
    }
    throw "Could not download the LOLDrivers list. $lastError"
}

function Test-VulnDriver {
    $cat = $VulnCategory
    $list = Get-LolDriverList
    $inv = @(Get-DriverInventory)
    $hashed = 0; $unreadable = 0
    $hits = New-Object System.Collections.Generic.List[object]
    $sameName = New-Object System.Collections.Generic.List[object]
    foreach ($d in $inv) {
        if (-not (Test-Path -LiteralPath $d.Path)) { continue }
        $h = $null
        try { $h = (Get-FileHash -LiteralPath $d.Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant(); $hashed++ }
        catch { $unreadable++; continue }
        $row = [pscustomobject]@{
            File = $d.FileName; Company = (Get-DriverCompany $d.Path); State = $d.State; StartMode = $d.StartMode
            Service = $d.Service; Path = $d.Path; SHA256 = $h; Listed = ''; Link = ''
        }
        if ($list.ByHash.ContainsKey($h)) {
            $e = $list.ByHash[$h]
            $row.Listed = $e.Category; $row.Link = 'https://www.loldrivers.io/drivers/{0}/' -f $e.Id
            $row | Add-Member -NotePropertyName Active -NotePropertyValue (Test-DriverActive $d)
            $hits.Add($row)
        }
        elseif ($list.Names.ContainsKey($d.FileName)) {
            $row.Listed = 'same name, different file'
            $row.Link = 'https://www.loldrivers.io/drivers/{0}/' -f $list.Names[$d.FileName].Id
            $sameName.Add($row)
        }
    }
    $note = 'Hashed {0} of {1} kernel driver files against {2} known-bad hashes from LOLDrivers (loldrivers.io).' -f $hashed, $inv.Count, $list.ByHash.Count
    if ($unreadable -gt 0) {
        $note += ' {0} could not be read' -f $unreadable
        if (-not $IsAdmin) { $note += '; run as administrator to hash them too' }
        $note += '.'
    }
    $note += ' A file-hash match is exact. LOLDrivers also lists some drivers only by Authenticode hash, which this check does not compute.'

    if ($hits.Count -gt 0) {
        $bad = @($hits | Where-Object { $_.Active -or $_.Listed -eq 'malicious' })
        $status = 'Warn'; if ($bad.Count -gt 0) { $status = 'Problem' }
        Add-Result 'vulns.drivers' $cat 'Known vulnerable or malicious drivers' $status `
            ('{0} confirmed by hash, {1} running, starting with Windows or malicious' -f $hits.Count, $bad.Count) `
            -Items ($hits | Select-Object File, Listed, Company, State, StartMode, Service, Path, SHA256, Link) -Detail $note `
            -Advice 'Update or uninstall the app that installed each driver (Company and Service say whose it is), restart, then run this again. Do not delete the .sys file by hand, which can stop Windows from starting. A "malicious" entry is malware, not a buggy driver: run a Microsoft Defender Offline scan. Keep Memory integrity and the Microsoft vulnerable driver blocklist on.'
    }
    else {
        Add-Result 'vulns.drivers' $cat 'Known vulnerable or malicious drivers' OK '0 confirmed by hash' -Detail $note
    }
    # The hash check settles the name-only leads from the Drivers section.
    foreach ($r in @($script:Results | Where-Object { $_.id -eq 'drivers.knownbad' -and $_.status -eq 'Warn' })) {
        $r.status = 'Info'
        $r.advice = 'Settled by the hash check: see "Known vulnerable or malicious drivers" under Vulnerabilities.'
    }
    if ($sameName.Count -gt 0) {
        Add-Result 'vulns.drivers.name' $cat 'Drivers that share a name with a listed one' Info ([string]$sameName.Count) `
            -Items ($sameName | Select-Object File, Company, State, StartMode, Path, SHA256, Link) `
            -Detail 'Fuzzy match: same file name as a driver on LOLDrivers, but a different hash. Usually a fixed or unlisted build.' `
            -Advice 'To validate: open the Link and compare the version and signer with the file''s Properties > Details tab. If the app that installed it has an update, install it.'
    }
}

# ---- CPU microcode: compare with Intel's newest published revision ----

# Reads Intel's microcode release notes (newest release first) and returns the newest
# revision for a family-model-stepping signature like '06-8d-01', with its release name.
function Find-IntelMicrocode([string[]]$Lines, [string]$Signature) {
    $release = ''; $section = ''; $best = $null
    foreach ($line in $Lines) {
        if ($line -match '^##\s+\[?(microcode-\d{8})') {
            if ($best) { return $best }
            $release = $Matches[1]; $section = ''; continue
        }
        if ($line -match '^###\s+(.+)$') { $section = $Matches[1]; continue }
        if ($section -match 'Removed') { continue }
        if ($line -notmatch '\|\s*([0-9a-fA-F]{2}-[0-9a-fA-F]{2}-[0-9a-fA-F]{2})/[0-9a-fA-F]{2}\s*\|(.*)$') { continue }
        if ($Matches[1].ToLowerInvariant() -ne $Signature) { continue }
        $revs = @([regex]::Matches($Matches[2], '\b[0-9a-fA-F]{8}\b') | ForEach-Object { $_.Value })
        if ($revs.Count -eq 0) { continue }
        $rev = [Convert]::ToUInt32($revs[-1], 16)
        $product = ($line -split '\|')[-1].Trim(); if (-not $product) { $product = ($line -split '\|')[-2].Trim() }
        if (-not $best -or $rev -gt $best.Revision) {
            $best = [pscustomobject]@{ Revision = $rev; Release = $release; Product = $product }
        }
    }
    return $best
}

function Test-VulnMicrocode {
    $cat = $VulnCategory
    $mc = Get-CpuMicrocode
    if (-not $mc) { Add-Result 'vulns.microcode' $cat 'CPU microcode' Skipped 'Not reported'; return }
    if ($mc.Vendor -ne 'GenuineIntel') {
        Add-Result 'vulns.microcode' $cat 'CPU microcode' Skipped ('{0} CPU' -f $mc.Vendor) `
            -Detail 'Only Intel publishes a machine-readable microcode list. AMD microcode reaches the PC through BIOS updates.' `
            -Advice 'Check the laptop maker''s support page for BIOS updates.'
        return
    }
    $text = Invoke-VulnWeb 'https://raw.githubusercontent.com/intel/Intel-Linux-Processor-Microcode-Data-Files/main/releasenote.md'
    $latest = Find-IntelMicrocode -Lines ([string]$text -split "`r?`n") -Signature $mc.Signature
    if (-not $latest) {
        Add-Result 'vulns.microcode' $cat 'CPU microcode' Info ('Revision 0x{0:x}, not in Intel''s list' -f $mc.Revision) `
            -Detail ('Intel''s release notes have no entry for signature {0}. Older CPUs drop off the list when Intel stops updating them.' -f $mc.Signature)
        return
    }
    $detail = 'Intel''s newest for this CPU ({0}) is revision 0x{1:x}, in {2}. Source: github.com/intel/Intel-Linux-Processor-Microcode-Data-Files.' -f $latest.Product, $latest.Revision, $latest.Release
    if ($mc.Revision -ge $latest.Revision) {
        Add-Result 'vulns.microcode' $cat 'CPU microcode' OK ('Revision 0x{0:x}, up to date' -f $mc.Revision) -Detail $detail
        return
    }
    # Laptop makers and Windows Update ship Intel's microcode weeks to months after Intel does.
    $released = [datetime]::ParseExact($latest.Release.Substring(10), 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
    $status = 'Info'; if (((Get-Date) - $released).TotalDays -gt 180) { $status = 'Warn' }
    Add-Result 'vulns.microcode' $cat 'CPU microcode' $status ('Revision 0x{0:x}, Intel has 0x{1:x}' -f $mc.Revision, $latest.Revision) `
        -Detail ($detail + ' Microcode fixes CPU flaws such as speculative execution bugs.') `
        -Advice 'Install any BIOS update on the laptop maker''s support page for this model, and keep Windows Update current, since both deliver microcode. If the maker has nothing newer, there is nothing to do by hand; Intel''s list is for Linux and reaches Windows PCs later.'
}

# ---------------------------------------------------------------------------
# Investigation mode (-Investigate). Read-only: it samples performance counters,
# the process list and the event log for a few minutes, then names the likely
# cause of slowness. Nothing is changed.
# ---------------------------------------------------------------------------

$InvestigateCategory = 'Investigation'

# Counter paths use the English names, which Get-Counter only accepts on English Windows.
$InvCounters = [ordered]@{
    CpuUtil    = '\Processor Information(_Total)\% Processor Utility'
    CpuPerf    = '\Processor Information(_Total)\% Processor Performance'
    CpuQueue   = '\System\Processor Queue Length'
    Dpc        = '\Processor(_Total)\% DPC Time'
    Intr       = '\Processor(_Total)\% Interrupt Time'
    AvailMB    = '\Memory\Available MBytes'
    CommitPct  = '\Memory\% Committed Bytes In Use'
    HardFaults = '\Memory\Pages Input/sec'
    DiskIdle   = '\PhysicalDisk(_Total)\% Idle Time'
    DiskLat    = '\PhysicalDisk(_Total)\Avg. Disk sec/Transfer'
    DiskBytes  = '\PhysicalDisk(_Total)\Disk Bytes/sec'
}

# Windows shell processes that normally stay well under these sizes (private bytes).
# Far above them usually means a leak that a restart of the process clears.
$ShellLimitsMB = @{
    StartMenuExperienceHost = 600; SearchHost = 800; ShellExperienceHost = 500; TextInputHost = 400
    explorer = 1500; dwm = 1500; Widgets = 600; PhoneExperienceHost = 600
}

function Get-InvStat([object[]]$Samples, [string]$Name) {
    # Average, minimum, maximum and 95th percentile of one sampled value, or $null.
    $v = @($Samples | ForEach-Object { $_.$Name } | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ })
    if ($v.Count -eq 0) { return $null }
    $m = $v | Measure-Object -Average -Maximum -Minimum
    $sorted = @($v | Sort-Object)
    $p95 = $sorted[[math]::Min($sorted.Count - 1, [math]::Max(0, [math]::Ceiling(0.95 * $sorted.Count) - 1))]
    return [pscustomobject]@{ Avg = $m.Average; Min = $m.Minimum; Max = $m.Maximum; P95 = $p95; Count = $v.Count }
}

# ACPI thermal zones, read through performance counters (PDH), not WMI: investigation mode makes
# no WMI queries while it samples, because on a struggling PC WmiPrvSE is often part of the load.
# Temperature is in kelvin. Many laptops report one coarse zone.
$InvThermalCounters = @(
    '\Thermal Zone Information(*)\Temperature'
    '\Thermal Zone Information(*)\% Passive Limit'
    '\Thermal Zone Information(*)\Throttle Reasons'
)

function ConvertFrom-InvThermalSample([object[]]$CounterSamples) {
    $temps = @(); $limits = @(); $throttle = $false
    foreach ($s in $CounterSamples) {
        $path = [string]$s.Path
        if ($path -notmatch 'thermal zone information') { continue }
        if ($path -match '\\temperature$' -and $s.CookedValue -gt 200) { $temps += ([double]$s.CookedValue - 273.15) }
        elseif ($path -match '% passive limit$') { $limits += [double]$s.CookedValue }
        elseif ($path -match 'throttle reasons$' -and $s.CookedValue -ne 0) { $throttle = $true }
    }
    if ($temps.Count -eq 0 -and $limits.Count -eq 0) { return $null }
    return [pscustomobject]@{
        TempC        = $(if ($temps.Count) { [math]::Round(($temps | Measure-Object -Maximum).Maximum) } else { $null })
        PassiveLimit = $(if ($limits.Count) { ($limits | Measure-Object -Minimum).Minimum } else { $null })
        Throttling   = $throttle
    }
}

function Get-InvIoSnapshot {
    $map = @{}
    foreach ($p in @(Get-CimInstance Win32_Process -Property ProcessId, Name, ReadTransferCount, WriteTransferCount -ErrorAction SilentlyContinue)) {
        $map[[int]$p.ProcessId] = [pscustomobject]@{ Name = ($p.Name -replace '\.exe$', ''); Bytes = [double]$p.ReadTransferCount + [double]$p.WriteTransferCount }
    }
    return $map
}

function Invoke-Investigation {
    $cat = $InvestigateCategory
    $cores = [Environment]::ProcessorCount
    # The only WMI queries in this mode run once here and once at the end, never per sample.
    $ramMB = [double](Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB
    $count = [math]::Max(2, [math]::Floor($Minutes * 60 / $IntervalSeconds))

    $lookup = @{}
    foreach ($k in $InvCounters.Keys) { $lookup[$InvCounters[$k].ToLower()] = $k }

    Write-Host ("    Watching for {0} minute(s), a sample every {1} s. Keep using the PC normally, especially whatever feels slow." -f $Minutes, $IntervalSeconds)
    $samples = New-Object System.Collections.Generic.List[object]
    $cpuByApp = @{}; $firstMem = @{}; $lastMem = @{}; $peakMem = @{}
    $prevCpu = $null; $prevTime = $null
    $ioStart = Get-InvIoSnapshot
    $startTime = Get-Date
    $counterError = $null

    for ($i = 1; $i -le $count; $i++) {
        $tick = Get-Date
        $row = [ordered]@{ Time = $tick.ToString('HH:mm:ss') }
        foreach ($k in $InvCounters.Keys) { $row[$k] = $null }
        $cs = $null
        try {
            $cs = Get-Counter -Counter (@($InvCounters.Values) + $InvThermalCounters) -ErrorAction SilentlyContinue -ErrorVariable cerr
            foreach ($s in @($cs.CounterSamples)) {
                $path = ($s.Path -replace '^\\\\[^\\]+', '').ToLower()
                if ($lookup.ContainsKey($path)) { $row[$lookup[$path]] = [math]::Round($s.CookedValue, 6) }
            }
            if ($cerr -and -not $counterError) { $counterError = $cerr[0].Exception.Message }
        }
        catch { if (-not $counterError) { $counterError = $_.Exception.Message } }

        $th = $(if ($cs) { ConvertFrom-InvThermalSample @($cs.CounterSamples) } else { $null })
        $row.TempC = $(if ($th) { $th.TempC } else { $null })
        $row.PassiveLimit = $(if ($th) { $th.PassiveLimit } else { $null })
        $row.Throttling = $(if ($th) { $th.Throttling } else { $null })

        # Per-app CPU (from CPU-time deltas) and private memory, added up per process name.
        $now = Get-Date
        $procs = @(Get-Process -ErrorAction SilentlyContinue)
        $cpuNow = @{}; $memNow = @{}
        foreach ($p in $procs) {
            if ($null -ne $p.CPU) { $cpuNow[$p.Id] = @($p.ProcessName, [double]$p.CPU) }
            $memNow[$p.ProcessName] = [double]$memNow[$p.ProcessName] + [double]$p.PrivateMemorySize64
        }
        if ($prevCpu) {
            $secs = ($now - $prevTime).TotalSeconds
            foreach ($id in $cpuNow.Keys) {
                if (-not $prevCpu.ContainsKey($id)) { continue }
                $d = $cpuNow[$id][1] - $prevCpu[$id][1]
                if ($d -le 0) { continue }
                $name = $cpuNow[$id][0]
                $cpuByApp[$name] = [double]$cpuByApp[$name] + (100 * $d / ($secs * $cores))
            }
        }
        $prevCpu = $cpuNow; $prevTime = $now
        foreach ($n in $memNow.Keys) {
            if (-not $firstMem.ContainsKey($n)) { $firstMem[$n] = $memNow[$n] }
            if ($memNow[$n] -gt [double]$peakMem[$n]) { $peakMem[$n] = $memNow[$n] }
        }
        $lastMem = $memNow

        $samples.Add([pscustomobject]$row)
        $status = 'Sample {0}/{1}: CPU {2}%, CPU speed {3}%, free memory {4:N1} GB, disk busy {5}%' -f $i, $count,
        $row.CpuUtil, $row.CpuPerf, ([double]$row.AvailMB / 1024), $(if ($null -ne $row.DiskIdle) { [math]::Round([math]::Max(0, 100 - [math]::Min(100, $row.DiskIdle))) } else { '?' })
        Write-Progress -Activity 'WinHealth investigation' -Status $status -PercentComplete (100 * $i / $count)

        if ($i -lt $count) {
            $wait = $IntervalSeconds - ((Get-Date) - $tick).TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
        }
    }
    Write-Progress -Activity 'WinHealth investigation' -Completed
    $ioEnd = Get-InvIoSnapshot
    $watchedSec = [math]::Max(1, ((Get-Date) - $startTime).TotalSeconds)
    $sampleCount = $samples.Count
    $all = $samples.ToArray()

    if ($null -eq (Get-InvStat $all 'CpuUtil')) {
        Add-Result 'invest.counters' $cat 'Performance counters' Error 'Could not read' -Detail $counterError `
            -Advice 'Investigation mode reads the English counter names, so it needs English Windows for now. If this is English Windows, run "lodctr /R" from an admin prompt to rebuild the counters.'
        return
    }

    $suspects = New-Object System.Collections.Generic.List[object]
    function Add-Suspect([int]$Score, [string]$Cause, [string]$Why) { $suspects.Add([pscustomobject]@{ Score = $Score; Cause = $Cause; Why = $Why }) }

    # ---- CPU load ----
    $util = Get-InvStat $all 'CpuUtil'
    $queue = Get-InvStat $all 'CpuQueue'
    $topCpu = @($cpuByApp.Keys | ForEach-Object { [pscustomobject]@{ App = $_; AvgCpuPct = [math]::Round($cpuByApp[$_] / [math]::Max(1, $sampleCount - 1), 1) } } |
        Sort-Object AvgCpuPct -Descending | Select-Object -First 10)
    $status = 'OK'; $advice = ''
    $topName = $(if ($topCpu.Count) { '{0} ({1}%)' -f $topCpu[0].App, $topCpu[0].AvgCpuPct } else { '' })
    if ($util.Avg -ge 80 -or $util.P95 -ge 98 -or ($queue -and $queue.Avg / $cores -gt 2)) {
        $status = 'Problem'; Add-Suspect 3 'The CPU is maxed out' ("CPU averaged {0:N0}% while watched; the top app was {1}." -f $util.Avg, $topName)
    }
    elseif ($util.Avg -ge 60) {
        $status = 'Warn'; Add-Suspect 2 'The CPU is very busy' ("CPU averaged {0:N0}%; the top app was {1}." -f $util.Avg, $topName)
    }
    if ($status -ne 'OK') { $advice = 'Look at the top apps below. If one should be idle, close or restart it; a browser tab or a dev tool stuck in a loop is common.' }
    Add-Result 'invest.cpu.load' $cat 'CPU load while watched' $status ('{0:N0}% average, {1:N0}% at the busiest' -f $util.Avg, $util.P95) `
        -Detail ('{0} logical processors. Processor queue averaged {1:N1}. "Utility" counts turbo, so it can pass 100%.' -f $cores, $(if ($queue) { $queue.Avg } else { 0 })) `
        -Items $topCpu -Advice $advice

    # ---- CPU speed and throttling ----
    $busy = @($all | Where-Object { $_.CpuUtil -ge 20 -and $null -ne $_.CpuPerf })
    $perfAll = Get-InvStat $all 'CpuPerf'
    $perfBusy = Get-InvStat $busy 'CpuPerf'
    $since = (Get-Date).AddDays(-7)
    $fwEvents = @()
    try { $fwEvents = @(Get-EventList @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Processor-Power'; Id = 37; StartTime = $since } 2000) } catch { Write-Verbose $_.Exception.Message }
    $bat = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
    $onBattery = [bool](@($bat | Where-Object { $_.BatteryStatus -eq 1 }).Count)
    $speedText = $(if ($perfBusy) { '{0:N0}% of rated speed while busy' -f $perfBusy.Avg } elseif ($perfAll) { '{0:N0}% of rated speed (PC was mostly idle)' -f $perfAll.Avg } else { 'Not readable' })
    $status = 'OK'; $advice = ''; $detailParts = @()
    $detailParts += 'Under load a CPU should run at or above 100% of its rated (base) speed thanks to turbo.'
    if ($onBattery) { $detailParts += 'The laptop was on battery, which lowers speed on purpose.' }
    if ($fwEvents.Count -gt 0) {
        $detailParts += ('Windows logged {0} "processor speed is being limited by system firmware" events in the last 7 days (most recent {1:yyyy-MM-dd HH:mm}).' -f $fwEvents.Count, $fwEvents[0].TimeCreated)
    }
    $slowWhileBusy = $perfBusy -and $perfBusy.Avg -lt 90 -and -not $onBattery
    if ($fwEvents.Count -gt 0 -or $slowWhileBusy) {
        $status = 'Warn'
        if ($fwEvents.Count -gt 0) { $speedText += '; firmware speed limits logged' }
        $score = 0; if ($fwEvents.Count -gt 0) { $score += 2 }; if ($slowWhileBusy) { $score += 1 }
        $why = @()
        if ($slowWhileBusy) { $why += ('the CPU ran at {0:N0}% of its rated speed while busy' -f $perfBusy.Avg) }
        if ($fwEvents.Count -gt 0) { $why += 'the firmware has been limiting processor speed' }
        Add-Suspect $score 'The CPU is being held below its rated speed' ((($why -join ' and ') + '.').Substring(0, 1).ToUpper() + (($why -join ' and ') + '.').Substring(1))
        $advice = 'Usual causes, most likely first: a charger that is not the original (USB-C or lower wattage), the laptop maker''s app set to a quiet or eco mode, heat (blocked vents, dust, a soft surface), or old BIOS. Plug in the original charger, pick the maker app''s performance mode, and check the laptop maker''s site for a BIOS update.'
        if ($onBattery) { $advice = 'Plug in the charger, then run again. ' + $advice }
    }
    Add-Result 'invest.cpu.speed' $cat 'CPU speed (throttling)' $status $speedText -Detail ($detailParts -join ' ') -Advice $advice

    # ---- Temperature ----
    $temp = Get-InvStat $all 'TempC'
    $passive = Get-InvStat $all 'PassiveLimit'
    $anyThrottle = [bool](@($all | Where-Object { $_.Throttling }).Count)
    if ($temp -or $passive) {
        $status = 'OK'; $advice = ''
        $val = $(if ($temp) { '{0:N0} C at the hottest' -f $temp.Max } else { 'Temperature not reported' })
        if (($passive -and $passive.Min -lt 100) -or $anyThrottle) {
            $status = 'Warn'; $val += (', cooling limit hit (down to {0:N0}%)' -f $passive.Min)
            Add-Suspect 2 'The laptop is overheating' 'Windows reported the thermal zone limiting the processor to cool it down.'
            $advice = 'Clean the vents, keep the laptop on a hard surface or a stand, and check the maker app''s fan settings.'
        }
        elseif ($temp -and $temp.Max -ge 95) {
            $status = 'Warn'
            $advice = 'Running this hot usually means the CPU is about to throttle. Clean the vents and use a hard surface or stand. (This reading comes from an ACPI thermal zone, which on some laptops is coarse; HWiNFO shows the real core temperatures.)'
        }
        Add-Result 'invest.thermal' $cat 'Temperature' $status $val -Detail 'From the ACPI thermal zone counters that Windows exposes; not every laptop reports a real sensor here.' -Advice $advice
    }

    # ---- Memory pressure ----
    $avail = Get-InvStat $all 'AvailMB'
    $commit = Get-InvStat $all 'CommitPct'
    $hard = Get-InvStat $all 'HardFaults'
    $status = 'OK'; $advice = ''
    $minFreePct = 100 * $avail.Min / $ramMB
    # Hard faults alone aren't memory pressure: apps loading files (right after sign-in, for one)
    # fault pages in with plenty of memory free. Count them only when free memory is also low.
    if ($commit.Max -ge 90 -or $minFreePct -lt 5 -or ($hard.Avg -ge 1000 -and $minFreePct -lt 15)) {
        $status = 'Problem'; Add-Suspect 3 'Memory is full, so Windows is swapping to disk' ('Free memory fell to {0:N1} GB and Windows read {1:N0} pages a second from disk on average.' -f ($avail.Min / 1024), $hard.Avg)
    }
    elseif ($minFreePct -lt 10 -or ($hard.Avg -ge 300 -and $minFreePct -lt 20) -or $commit.Max -ge 80) {
        $status = 'Warn'; Add-Suspect 2 'Memory is tight' ('Free memory fell to {0:N1} GB; hard page faults averaged {1:N0} a second.' -f ($avail.Min / 1024), $hard.Avg)
    }
    if ($status -ne 'OK') { $advice = 'Close the biggest apps below that you aren''t using. If this is normal for your work, more RAM is the real fix.' }
    $topMem = @($lastMem.Keys | ForEach-Object { [pscustomobject]@{ App = $_; PrivateMB = [math]::Round($lastMem[$_] / 1MB) } } | Sort-Object PrivateMB -Descending | Select-Object -First 10)
    Add-Result 'invest.memory' $cat 'Memory pressure' $status ('{0:N1} GB free at the lowest, commit {1:N0}% at the highest' -f ($avail.Min / 1024), $commit.Max) `
        -Detail ('Hard page faults (reads from the page file or mapped files): {0:N0}/s average, {1:N0}/s at the busiest. Short bursts are normal; a steady high rate is what feels slow.' -f $hard.Avg, $hard.P95) `
        -Items $topMem -Advice $advice

    # ---- Memory leaks: Windows shell processes far over normal, or anything growing fast ----
    $leaks = @()
    foreach ($n in $lastMem.Keys) {
        $mb = $lastMem[$n] / 1MB
        $grow = $(if ($firstMem.ContainsKey($n)) { ($lastMem[$n] - $firstMem[$n]) / 1MB } else { 0 })
        $limit = $ShellLimitsMB[$n]
        $reason = ''
        if ($limit -and $mb -gt $limit) { $reason = ('Windows shell process, normally under {0} MB' -f $limit) }
        elseif ($grow -gt 300 -and $firstMem[$n] -gt 0 -and ($grow * 1MB / $firstMem[$n]) -gt 0.25) { $reason = 'Grew fast while watched' }
        if ($reason) {
            $started = ''
            $p = Get-Process -Name $n -ErrorAction SilentlyContinue | Sort-Object StartTime -ErrorAction SilentlyContinue | Select-Object -First 1
            try { if ($p.StartTime) { $started = $p.StartTime.ToString('yyyy-MM-dd HH:mm') } } catch { Write-Verbose $_.Exception.Message }
            $leaks += [pscustomobject]@{ App = $n; PrivateMB = [math]::Round($mb); GrewMB = [math]::Round($grow); RunningSince = $started; Why = $reason }
        }
    }
    if ($leaks.Count -gt 0) {
        $shell = @($leaks | Where-Object { $ShellLimitsMB.ContainsKey($_.App) })
        $first = @($leaks | Sort-Object PrivateMB -Descending)[0]
        Add-Suspect $(if ($shell.Count) { 2 } else { 1 }) 'An app is leaking memory' ('{0} is using {1:N0} MB ({2}).' -f $first.App, $first.PrivateMB, ($first.Why.Substring(0, 1).ToLower() + $first.Why.Substring(1)))
        $adv = 'Restarting the leaking app gives the memory back. For Windows shell processes, signing out or restarting Windows does it; the Start menu (StartMenuExperienceHost) can also be ended in Task Manager, and Windows starts it again. If it keeps coming back, check for Windows updates.'
        Add-Result 'invest.leaks' $cat 'Possible memory leaks' Warn ([string]$leaks.Count) -Items $leaks -Advice $adv
    }
    else {
        Add-Result 'invest.leaks' $cat 'Possible memory leaks' OK 'None seen'
    }

    # ---- Disk ----
    $idle = Get-InvStat $all 'DiskIdle'
    $lat = Get-InvStat $all 'DiskLat'
    $bytes = Get-InvStat $all 'DiskBytes'
    if ($idle) {
        $busyAvg = [math]::Max(0, 100 - [math]::Min(100, $idle.Avg))
        $busyPeak = [math]::Max(0, 100 - [math]::Min(100, $idle.Min))
        $latAvg = $(if ($lat) { $lat.Avg * 1000 } else { 0 }); $latP95 = $(if ($lat) { $lat.P95 * 1000 } else { 0 })
        $io = @()
        foreach ($id in $ioEnd.Keys) {
            if (-not $ioStart.ContainsKey($id)) { continue }
            $d = $ioEnd[$id].Bytes - $ioStart[$id].Bytes
            if ($d -gt 0) { $io += [pscustomobject]@{ App = $ioEnd[$id].Name; Bytes = $d } }
        }
        $topIo = @($io | Group-Object App | ForEach-Object { [pscustomobject]@{ App = $_.Name; MBperSec = [math]::Round((($_.Group | Measure-Object Bytes -Sum).Sum / 1MB) / $watchedSec, 1) } } |
            Sort-Object MBperSec -Descending | Select-Object -First 10)
        $status = 'OK'; $advice = ''
        if ($busyAvg -ge 60 -or $latAvg -ge 25) {
            $status = 'Problem'; Add-Suspect 3 'The disk is overloaded' ('The disk was busy {0:N0}% of the time with {1:N0} ms average response.' -f $busyAvg, $latAvg)
        }
        elseif ($busyAvg -ge 30 -or $latP95 -ge 50) {
            $status = 'Warn'; Add-Suspect 2 'The disk is often busy' ('Disk busy {0:N0}% on average; slowest responses around {1:N0} ms.' -f $busyAvg, $latP95)
        }
        if ($status -ne 'OK') { $advice = 'See which apps read and write the most below. Sync clients (OneDrive, Google Drive), antivirus scans, indexing and updates are the usual ones.' }
        Add-Result 'invest.disk' $cat 'Disk load' $status ('Busy {0:N0}% on average, {1:N0}% at the peak; {2:N1} ms average response' -f $busyAvg, $busyPeak, $latAvg) `
            -Detail ('Throughput averaged {0:N1} MB/s. Read and write totals per app include network and device I/O, not only disk.' -f ($bytes.Avg / 1MB)) `
            -Items $topIo -Advice $advice
    }

    # ---- Driver interrupt time (stutter, audio crackle, lag spikes) ----
    $dpc = Get-InvStat $all 'Dpc'; $intr = Get-InvStat $all 'Intr'
    if ($dpc -and $intr) {
        $sum = $dpc.Avg + $intr.Avg; $peak = $dpc.Max + $intr.Max
        $status = 'OK'; $advice = ''
        if ($sum -ge 10) { $status = 'Problem'; Add-Suspect 3 'A driver is hogging the CPU' ('Driver interrupt time averaged {0:N1}% of CPU.' -f $sum) }
        elseif ($sum -ge 5 -or $peak -ge 20) { $status = 'Warn'; Add-Suspect 2 'A driver is causing lag spikes' ('Driver interrupt time peaked at {0:N1}% of CPU.' -f $peak) }
        if ($status -ne 'OK') { $advice = 'High driver time usually comes from network, audio, graphics or storage drivers. Update them from the laptop maker; LatencyMon names the exact driver.' }
        Add-Result 'invest.dpc' $cat 'Driver interrupt time (DPC and ISR)' $status ('{0:N1}% average, {1:N1}% at the peak' -f $sum, $peak) -Advice $advice
    }

    # ---- App hangs in the last 7 days ----
    $hangs = @()
    try { $hangs = @(Get-EventList @{ LogName = 'Application'; ProviderName = 'Application Hang'; Id = 1002; StartTime = $since } 500) } catch { Write-Verbose $_.Exception.Message }
    if ($hangs.Count -gt 0) {
        $items = $hangs | ForEach-Object { [string]$_.Properties[0].Value } | Group-Object | Sort-Object Count -Descending | Select-Object -First 8 |
            ForEach-Object { [pscustomobject]@{ App = $_.Name; Hangs = $_.Count } }
        Add-Result 'invest.hangs' $cat 'Apps that stopped responding (7 days)' $(if ($hangs.Count -ge 5) { 'Warn' } else { 'Info' }) ([string]$hangs.Count) -Items $items
    }

    # ---- Verdict ----
    $ranked = @($suspects | Sort-Object Score -Descending)
    $strong = @($ranked | Where-Object { $_.Score -ge 2 })
    if ($strong.Count -gt 0) {
        $items = $ranked | ForEach-Object { [pscustomobject]@{ Strength = $(switch ($_.Score) { { $_ -ge 3 } { 'Strong' } 2 { 'Likely' } default { 'Possible' } }); Cause = $_.Cause; Evidence = $_.Why } }
        $value = $strong[0].Cause
        if ($strong.Count -gt 1) { $value += (', plus {0} more' -f ($strong.Count - 1)) }
        Add-Result 'invest.verdict' $cat 'Likely cause of slowness' Warn $value -Detail $strong[0].Why -Items $items `
            -Advice 'Each cause has its own row below with what to do. Fix the first one, then run -Investigate again to see what is left.'
    }
    else {
        Add-Result 'invest.verdict' $cat 'Likely cause of slowness' OK 'Nothing stood out while watched' `
            -Detail ('CPU, speed, memory, disk and driver time all looked normal over {0:N0} minute(s).' -f ($watchedSec / 60)) `
            -Advice 'Run it again while the slowness is actually happening, or for longer (-Minutes 15). Graphics card load and network speed are not measured yet.'
    }

    $timeline = $all | ForEach-Object {
        [pscustomobject]@{
            Time = $_.Time; CpuPct = $_.CpuUtil; SpeedPct = $_.CpuPerf; FreeGB = $(if ($null -ne $_.AvailMB) { [math]::Round($_.AvailMB / 1024, 1) } else { $null })
            HardFaultsPerSec = $_.HardFaults; DiskBusyPct = $(if ($null -ne $_.DiskIdle) { [math]::Round([math]::Max(0, 100 - [math]::Min(100, $_.DiskIdle))) } else { $null })
            DiskMs = $(if ($null -ne $_.DiskLat) { [math]::Round($_.DiskLat * 1000, 1) } else { $null }); TempC = $_.TempC
        }
    }
    Add-Result 'invest.timeline' $cat 'Samples' Info ('{0} samples over {1:N1} minutes' -f $sampleCount, ($watchedSec / 60)) -Items $timeline
}

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------

function ConvertTo-HtmlText([object]$Value) {
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function ConvertTo-HtmlReport($Report) {
    $sb = New-Object System.Text.StringBuilder
    $counts = @{}
    foreach ($s in 'Problem', 'Warn', 'OK', 'Info', 'Skipped', 'Error') { $counts[$s] = @($Report.results | Where-Object status -eq $s).Count }

    [void]$sb.Append(@"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Windows health report</title>
<style>
:root { --bg:#f7f7f5; --card:#fff; --text:#1d1d1b; --muted:#6b6b66; --line:#e4e4df;
  --ok:#2f7d4f; --warn:#a86a00; --problem:#b3261e; --info:#3b6ea8; --skip:#77776f; }
@media (prefers-color-scheme: dark) { :root { --bg:#171716; --card:#222220; --text:#ececea; --muted:#a3a39c; --line:#353532;
  --ok:#6cc58f; --warn:#e3a93a; --problem:#f2786f; --info:#86b2e6; --skip:#9a9a92; } }
* { box-sizing:border-box }
body { margin:0; background:var(--bg); color:var(--text); font:15px/1.5 "Segoe UI", system-ui, sans-serif }
main { max-width:980px; margin:0 auto; padding:24px 16px 64px }
h1 { font-size:24px; margin:0 0 4px } h2 { font-size:17px; margin:28px 0 8px }
.meta { color:var(--muted); font-size:13px }
.summary { display:flex; gap:8px; flex-wrap:wrap; margin:16px 0 }
.chip { background:var(--card); border:1px solid var(--line); border-radius:8px; padding:6px 12px; font-weight:600 }
.row { background:var(--card); border:1px solid var(--line); border-radius:8px; padding:12px 14px; margin:8px 0 }
.head { display:flex; gap:10px; align-items:baseline; flex-wrap:wrap }
.check { font-weight:600 } .value { color:var(--text) }
.pill { font-size:12px; font-weight:700; padding:1px 8px; border-radius:99px; border:1px solid currentColor }
.OK { color:var(--ok) } .Warn { color:var(--warn) } .Problem { color:var(--problem) } .Info { color:var(--info) }
.Skipped, .Error { color:var(--skip) }
.detail { color:var(--muted); font-size:13px; margin-top:4px }
.advice { margin-top:6px; font-size:14px }
details { margin-top:8px } summary { cursor:pointer; color:var(--muted); font-size:13px }
.tbl { overflow-x:auto } table { border-collapse:collapse; font-size:13px; margin-top:6px; width:100% }
th, td { text-align:left; padding:4px 8px; border-bottom:1px solid var(--line); vertical-align:top; word-break:break-word }
th { color:var(--muted); font-weight:600 }
</style></head><body><main>
"@)
    [void]$sb.Append(('<h1>Windows health report</h1><div class="meta">{0} &middot; {1} &middot; {2}{3} &middot; WinHealth {4}</div>' -f
            (ConvertTo-HtmlText $Report.computer), (ConvertTo-HtmlText ([datetime]$Report.generated).ToString('yyyy-MM-dd HH:mm')),
            $(if ($Report.isAdmin) { 'run as admin' } else { 'run as normal user' }),
            $(if ($Report.investigate) { (', investigation over {0} min' -f $Report.investigate.minutes) } elseif ($Report.deep) { ', deep checks' } else { '' }),
            (ConvertTo-HtmlText $Report.version)))
    [void]$sb.Append('<div class="summary">')
    foreach ($s in 'Problem', 'Warn', 'OK', 'Info', 'Skipped', 'Error') {
        if ($counts[$s] -gt 0) { [void]$sb.Append(('<span class="chip {0}">{1} {0}</span>' -f $s, $counts[$s])) }
    }
    [void]$sb.Append('</div>')

    $order = @{ Problem = 0; Warn = 1; Error = 2; Info = 3; OK = 4; Skipped = 5 }
    foreach ($group in ($Report.results | Group-Object category)) {
        [void]$sb.Append(('<h2>{0}</h2>' -f (ConvertTo-HtmlText $group.Name)))
        foreach ($r in ($group.Group | Sort-Object { $order[$_.status] })) {
            [void]$sb.Append(('<div class="row"><div class="head"><span class="pill {0}">{0}</span><span class="check">{1}</span><span class="value">{2}</span></div>' -f
                    $r.status, (ConvertTo-HtmlText $r.check), (ConvertTo-HtmlText $r.value)))
            if ($r.detail) { [void]$sb.Append(('<div class="detail">{0}</div>' -f (ConvertTo-HtmlText $r.detail))) }
            if ($r.advice) { [void]$sb.Append(('<div class="advice">{0}</div>' -f (ConvertTo-HtmlText $r.advice))) }
            $items = @($r.items)
            if ($items.Count -gt 0) {
                $cols = @($items[0].PSObject.Properties.Name)
                [void]$sb.Append(('<details><summary>Show {0} item(s)</summary><div class="tbl"><table><tr>' -f $items.Count))
                foreach ($c in $cols) { [void]$sb.Append(('<th>{0}</th>' -f (ConvertTo-HtmlText $c))) }
                [void]$sb.Append('</tr>')
                foreach ($it in $items) {
                    [void]$sb.Append('<tr>')
                    foreach ($c in $cols) { [void]$sb.Append(('<td>{0}</td>' -f (ConvertTo-HtmlText $it.$c))) }
                    [void]$sb.Append('</tr>')
                }
                [void]$sb.Append('</table></div></details>')
            }
            [void]$sb.Append('</div>')
        }
    }
    [void]$sb.Append('<p class="meta">This report was made by a read-only check. Nothing on this PC was changed.</p></main></body></html>')
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

Write-Host ''
Write-Host "WinHealth $ScriptVersion - read-only health check. Nothing on this PC will be changed."
if (-not $IsAdmin) { Write-Host 'Running as a normal user. A few checks will be skipped; run as admin for the full picture.' -ForegroundColor DarkYellow }
Write-Host ''

if ($Investigate) {
    Invoke-Check 'Investigation' { Invoke-Investigation }
    Invoke-Check 'System' { Test-SystemInfo }
}
else {
Invoke-Check 'System' { Test-SystemInfo }
Invoke-Check 'Updates' { Test-WindowsUpdate }
Invoke-Check 'Startup' { Test-Startup }
Invoke-Check 'Storage' { Test-Storage }
Invoke-Check 'Power' { Test-Power }
Invoke-Check 'Drivers' { Test-Driver }
Invoke-Check 'Drivers: known-vulnerable names' { Test-VulnerableDriverName }
Invoke-Check 'Firmware' { Test-Firmware }
Invoke-Check 'Processes' { Test-Process }
Invoke-Check 'Security' { Test-Security }
Invoke-Check 'Stability' { Test-Stability }
Invoke-Check 'Hardening: account and sign-in' { Test-HardeningAccount }
Invoke-Check 'Hardening: Defender' { Test-HardeningDefender }
Invoke-Check 'Hardening: device security' { Test-HardeningDevice }
Invoke-Check 'Hardening: drive encryption' { Test-HardeningDisk }
Invoke-Check 'Hardening: exposure' { Test-HardeningExposure }
Invoke-Check 'Ransomware readiness' { Test-Ransomware }
if ($Deep) {
    Invoke-Check 'Pending updates' { Test-PendingUpdate }
    Invoke-Check 'System files' { Test-SystemFile }
}
if ($VulnScan) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Invoke-Check 'Vulnerabilities: Windows' { Test-VulnWindows }
    $script:NvdKey = $null
    try { $script:NvdKey = Get-NvdApiKey } catch { Write-Host '    Could not get an NVD API key; continuing without one.' -ForegroundColor DarkYellow }
    Invoke-Check 'Vulnerabilities: apps' { Test-VulnApp }
    Invoke-Check 'Vulnerabilities: drivers' { Test-VulnDriver }
    Invoke-Check 'Vulnerabilities: CPU microcode' { Test-VulnMicrocode }
    $script:NvdKey = $null
    Remove-Variable NvdApiKey -ErrorAction SilentlyContinue
}
else {
    Add-Result 'vulns.notrun' $VulnCategory 'Known vulnerabilities (CVEs)' Skipped 'Not checked' `
        -Advice 'Run again with -VulnScan to compare Windows, outdated apps, kernel drivers and CPU microcode against Microsoft, NVD, LOLDrivers and Intel data. It goes online and takes a few minutes.'
}
}

$report = [pscustomobject]@{
    schema    = 'winhealth.report/1'
    tool      = 'WinHealth'
    version   = $ScriptVersion
    generated = (Get-Date).ToString('o')
    computer  = $env:COMPUTERNAME
    isAdmin   = $IsAdmin
    deep      = [bool]$Deep
    vulnScan  = [bool]$VulnScan
    investigate = $(if ($Investigate) { [pscustomobject]@{ minutes = $Minutes; intervalSeconds = $IntervalSeconds } } else { $null })
    results   = $script:Results
}

New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$jsonPath = Join-Path $OutDir "winhealth-$stamp.json"
$htmlPath = Join-Path $OutDir "winhealth-$stamp.html"
# UTF-8 without a BOM: Out-File -Encoding utf8 adds one in Windows PowerShell 5.1.
$utf8 = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText($jsonPath, ($report | ConvertTo-Json -Depth 6), $utf8)
[IO.File]::WriteAllText($htmlPath, (ConvertTo-HtmlReport $report), $utf8)

Write-Host ''
$attention = @($script:Results | Where-Object { $_.status -in 'Problem', 'Warn' })
if ($attention.Count -eq 0) {
    Write-Host 'Nothing needs attention.' -ForegroundColor Green
}
else {
    Write-Host ('{0} item(s) need attention:' -f $attention.Count)
    foreach ($r in ($attention | Sort-Object { if ($_.status -eq 'Problem') { 0 } else { 1 } })) {
        $color = 'Yellow'; if ($r.status -eq 'Problem') { $color = 'Red' }
        Write-Host ('  [{0}] {1}: {2}' -f $r.status, $r.check, $r.value) -ForegroundColor $color
    }
}
$verdict = $script:Results | Where-Object { $_.id -eq 'invest.verdict' } | Select-Object -First 1
if ($verdict) {
    Write-Host ''
    Write-Host ('Likely cause: {0}' -f $verdict.value) -ForegroundColor Cyan
    if ($verdict.detail) { Write-Host ('  {0}' -f $verdict.detail) }
}
Write-Host ''
Write-Host "Report: $htmlPath"
Write-Host "Data:   $jsonPath"
if (-not $NoOpen) { Start-Process $htmlPath }
