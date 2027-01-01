#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    WinPulse engine: signatures, sample history and rule evaluation. No Windows calls in here.

.DESCRIPTION
    Everything in this module is plain logic, so it runs and is tested on any OS. WinPulse.ps1 does
    the Windows work (counters, processes, event log, notifications) and feeds samples in.

    A signature is a .psd1 data file with one or more conditions. All conditions must hold for the
    signature's For time before it alerts, and it alerts again only after its Cooldown.

    Condition kinds:
      @{ Metric = 'cpu.perf'; Op = '<'; Value = 90 }                     latest value vs a number
      @{ Metric = 'proc.*.privMB'; Op = 'rising'; Window = '3h'; MinChange = 500 }   steady growth
      @{ Event = @{ LogName = 'System'; Id = 37 }; Window = '6h'; Op = '>='; Value = 3 }   event count
#>

Set-StrictMode -Version Latest

$script:Ops = @('>', '>=', '<', '<=', 'rising')
$script:Severities = @('Info', 'Warn', 'Problem')

function ConvertTo-PulseTimeSpan {
    <#
    .SYNOPSIS
        Turns '90s', '5m', '2h', '1d', a number of seconds or a TimeSpan into a TimeSpan.
    #>
    [CmdletBinding()]
    [OutputType([timespan])]
    param([Parameter(Mandatory)][AllowNull()] $Value)
    if ($null -eq $Value) { return [timespan]::Zero }
    if ($Value -is [timespan]) { return $Value }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) { return [timespan]::FromSeconds([double]$Value) }
    $text = ([string]$Value).Trim().ToLowerInvariant()
    if ($text -match '^(\d+(?:\.\d+)?)\s*(s|m|h|d)?$') {
        $n = [double]$Matches[1]
        $unit = if ($Matches.Count -gt 2 -and $Matches[2]) { $Matches[2] } else { 's' }
        switch ($unit) {
            's' { return [timespan]::FromSeconds($n) }
            'm' { return [timespan]::FromMinutes($n) }
            'h' { return [timespan]::FromHours($n) }
            'd' { return [timespan]::FromDays($n) }
        }
    }
    throw "Not a duration: '$Value'. Use a number with s, m, h or d, like '5m'."
}

function Format-PulseTimeSpan {
    # '5 minutes', '3 hours', '90 seconds': for alert text.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][timespan] $TimeSpan)
    if ($TimeSpan.TotalSeconds -lt 120) { return ('{0:N0} seconds' -f $TimeSpan.TotalSeconds) }
    if ($TimeSpan.TotalMinutes -lt 120) { return ('{0:N0} minutes' -f $TimeSpan.TotalMinutes) }
    if ($TimeSpan.TotalHours -lt 48) { return ('{0:N0} hours' -f $TimeSpan.TotalHours) }
    return ('{0:N0} days' -f $TimeSpan.TotalDays)
}

function Get-PulseConditionList {
    # The signature's conditions as an array, whether the file had one hashtable or several.
    param($Signature)
    if (-not $Signature.ContainsKey('Conditions') -or $null -eq $Signature.Conditions) { return }
    foreach ($c in @($Signature.Conditions)) { $c }
}

function Test-PulseSignature {
    <#
    .SYNOPSIS
        Checks one signature hashtable and emits a message for each problem. Nothing means valid.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Signature)
    if ($Signature -isnot [hashtable]) { 'The file must hold one hashtable: @{ ... }.'; return }
    foreach ($k in 'Id', 'Title', 'Message') {
        if (-not $Signature.ContainsKey($k) -or -not [string]$Signature[$k]) { "Missing $k." }
    }
    if ($Signature.ContainsKey('Id') -and [string]$Signature.Id -notmatch '^[a-z0-9][a-z0-9.\-]*$') {
        "Id '$($Signature.Id)' must be lower case letters, digits, dots and dashes."
    }
    if ($Signature.ContainsKey('Severity') -and $script:Severities -notcontains [string]$Signature.Severity) {
        "Severity must be one of: $($script:Severities -join ', ')."
    }
    foreach ($k in 'For', 'Cooldown') {
        if ($Signature.ContainsKey($k)) {
            try { $null = ConvertTo-PulseTimeSpan $Signature[$k] } catch { "${k}: $($_.Exception.Message)" }
        }
    }
    $conditions = @(Get-PulseConditionList $Signature)
    if ($conditions.Count -eq 0) { 'Needs at least one condition in Conditions.' }
    $patterns = @{}
    $i = 0
    foreach ($c in $conditions) {
        $i++
        if ($c -isnot [hashtable]) { "Condition $i must be a hashtable."; continue }
        $op = [string]$c.Op
        if ($script:Ops -notcontains $op) { "Condition ${i}: Op must be one of $($script:Ops -join ' ')." }
        $isEvent = $c.ContainsKey('Event')
        if ($isEvent) {
            if ($c.Event -isnot [hashtable] -or -not $c.Event.ContainsKey('LogName')) { "Condition ${i}: Event needs at least LogName." }
            if (-not $c.ContainsKey('Window')) { "Condition ${i}: an Event condition needs a Window." }
            if ($op -eq 'rising') { "Condition ${i}: an Event condition counts events, so it can't use 'rising'." }
        }
        elseif (-not [string]$c.Metric) { "Condition ${i}: needs Metric or Event." }
        else {
            $m = [string]$c.Metric
            $stars = ([regex]::Matches($m, '\*')).Count
            if ($stars -gt 1) { "Condition ${i}: only one * is allowed in a metric name." }
            if ($stars -eq 1) { $patterns[$m] = $true }
        }
        if ($op -eq 'rising') {
            if (-not $c.ContainsKey('Window')) { "Condition ${i}: 'rising' needs a Window." }
            if (-not $c.ContainsKey('MinChange')) { "Condition ${i}: 'rising' needs MinChange." }
        }
        elseif ($op -and -not $c.ContainsKey('Value')) { "Condition ${i}: needs a Value to compare with." }
        if ($c.ContainsKey('Window')) {
            try { $null = ConvertTo-PulseTimeSpan $c.Window } catch { "Condition ${i}: Window: $($_.Exception.Message)" }
        }
    }
    if ($patterns.Count -gt 1) { 'All wildcard conditions in one signature must use the same metric name.' }
}

function Import-PulseSignature {
    <#
    .SYNOPSIS
        Loads every *.psd1 signature from the given folders, in order. A later folder's signature
        with the same Id replaces the earlier one, so personal tuning can live outside the repo.
        Emits one object: Signatures (valid, enabled) and Problems (file plus message).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]] $Path)
    $byId = [ordered]@{}
    $problems = New-Object System.Collections.Generic.List[object]
    foreach ($dir in $Path) {
        if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.psd1' -File | Sort-Object Name)) {
            $why = $null
            # Import-PowerShellDataFile reports a parse error without throwing, so check for $null too.
            $sig = $null
            try { $sig = Import-PowerShellDataFile -LiteralPath $file.FullName -ErrorAction Stop } catch { $sig = $null; $why = $_.Exception.Message }
            if ($null -eq $sig) {
                if (-not $why) { $why = 'not a valid .psd1 data file' }
                $problems.Add([pscustomobject]@{ File = $file.FullName; Message = "Could not read: $why" }); continue
            }
            $errors = @(Test-PulseSignature -Signature $sig)
            if ($errors.Count -gt 0) {
                foreach ($e in $errors) { $problems.Add([pscustomobject]@{ File = $file.FullName; Message = $e }) }
                continue
            }
            $sig['Source'] = $file.FullName
            $byId[[string]$sig.Id] = $sig
        }
    }
    $enabled = @($byId.Values | Where-Object { -not $_.ContainsKey('Enabled') -or $_.Enabled })
    [pscustomobject]@{ Signatures = $enabled; Problems = $problems.ToArray() }
}

#region History -------------------------------------------------------------------------------------

function Initialize-PulseHistory {
    <#
    .SYNOPSIS
        An empty sample history: metric name -> parallel lists of times (ticks) and values.
        Plain typed lists, not objects, so hours of samples stay small.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    return @{}
}

function Add-PulseSample {
    <#
    .SYNOPSIS
        Adds one value per metric at Time, and drops points older than MaxAge.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $History,
        [Parameter(Mandatory)][datetime] $Time,
        [Parameter(Mandatory)][hashtable] $Metric,
        [timespan] $MaxAge = [timespan]::FromHours(4)
    )
    foreach ($name in $Metric.Keys) {
        $v = $Metric[$name]
        if ($null -eq $v) { continue }
        if (-not $History.ContainsKey($name)) {
            $History[$name] = @{ T = New-Object 'System.Collections.Generic.List[long]'; V = New-Object 'System.Collections.Generic.List[double]' }
        }
        $History[$name].T.Add($Time.Ticks)
        $History[$name].V.Add([double]$v)
    }
    $cutoff = $Time.Ticks - $MaxAge.Ticks
    $empty = New-Object System.Collections.Generic.List[string]
    foreach ($name in @($History.Keys)) {
        $s = $History[$name]
        $drop = 0
        while ($drop -lt $s.T.Count -and $s.T[$drop] -lt $cutoff) { $drop++ }
        if ($drop -gt 0) { $s.T.RemoveRange(0, $drop); $s.V.RemoveRange(0, $drop) }
        if ($s.T.Count -eq 0) { $empty.Add($name) }
    }
    foreach ($name in $empty) { $History.Remove($name) }
}

function Get-PulseLatest {
    # Latest point of a metric as @{ Time; Value }, or $null.
    param([hashtable] $History, [string] $Name)
    if (-not $History.ContainsKey($Name)) { return $null }
    $s = $History[$Name]
    $n = $s.T.Count
    if ($n -eq 0) { return $null }
    return @{ Time = [datetime]$s.T[$n - 1]; Value = $s.V[$n - 1] }
}

function Get-PulseTrend {
    <#
    .SYNOPSIS
        How a metric moved over a window: change, slope per hour, fit (R squared), the largest
        fall from a running peak (percent of that peak) and how much of the window has data.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $History,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][timespan] $Window
    )
    if (-not $History.ContainsKey($Name)) { return $null }
    $s = $History[$Name]
    $from = $Now.Ticks - $Window.Ticks
    $xs = New-Object System.Collections.Generic.List[double]
    $ys = New-Object System.Collections.Generic.List[double]
    $firstTick = $null
    for ($i = 0; $i -lt $s.T.Count; $i++) {
        if ($s.T[$i] -lt $from) { continue }
        if ($null -eq $firstTick) { $firstTick = $s.T[$i] }
        $xs.Add(([double]($s.T[$i] - $from)) / [timespan]::TicksPerHour)
        $ys.Add($s.V[$i])
    }
    $n = $xs.Count
    if ($n -lt 3) { return $null }
    $mx = 0.0; $my = 0.0
    for ($i = 0; $i -lt $n; $i++) { $mx += $xs[$i]; $my += $ys[$i] }
    $mx /= $n; $my /= $n
    $sxy = 0.0; $sxx = 0.0; $syy = 0.0
    for ($i = 0; $i -lt $n; $i++) {
        $dx = $xs[$i] - $mx; $dy = $ys[$i] - $my
        $sxy += $dx * $dy; $sxx += $dx * $dx; $syy += $dy * $dy
    }
    $slope = if ($sxx -gt 0) { $sxy / $sxx } else { 0.0 }
    $fit = if ($sxx -gt 0 -and $syy -gt 0) { ($sxy * $sxy) / ($sxx * $syy) } else { 0.0 }
    $peak = $ys[0]; $maxDrop = 0.0
    for ($i = 1; $i -lt $n; $i++) {
        if ($ys[$i] -gt $peak) { $peak = $ys[$i] }
        elseif ($peak -gt 0) {
            $drop = 100 * ($peak - $ys[$i]) / $peak
            if ($drop -gt $maxDrop) { $maxDrop = $drop }
        }
    }
    [pscustomobject]@{
        Change       = $ys[$n - 1] - $ys[0]
        SlopePerHour = $slope
        Fit          = $fit
        MaxDropPct   = $maxDrop
        Coverage     = ([double]($Now.Ticks - $firstTick)) / $Window.Ticks
        Points       = $n
        Last         = $ys[$n - 1]
    }
}

#endregion

#region Evaluation ----------------------------------------------------------------------------------

function Get-PulseEventKey {
    # The history name that holds the event count for one Event condition.
    param([string] $SignatureId, [int] $Index)
    return ('event.{0}.{1}' -f $SignatureId, $Index)
}

function Get-PulseEventQuery {
    <#
    .SYNOPSIS
        Every Event condition across the signatures, as Key, Filter and Window, so the sampler
        can count matching events and store the count under Key.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Signatures)
    foreach ($sig in $Signatures) {
        $i = 0
        foreach ($c in @(Get-PulseConditionList $sig)) {
            $i++
            if (-not $c.ContainsKey('Event')) { continue }
            [pscustomobject]@{ Key = (Get-PulseEventKey $sig.Id $i); Filter = $c.Event; Window = (ConvertTo-PulseTimeSpan $c.Window) }
        }
    }
}

function Get-PulseMaxWindow {
    # The longest Window any signature needs, so the history keeps enough data.
    param([object[]] $Signatures)
    $max = [timespan]::FromHours(1)
    foreach ($sig in $Signatures) {
        foreach ($c in @(Get-PulseConditionList $sig)) {
            if ($c.ContainsKey('Window') -and -not $c.ContainsKey('Event')) {
                $w = ConvertTo-PulseTimeSpan $c.Window
                if ($w -gt $max) { $max = $w }
            }
        }
    }
    return $max
}

function Test-PulseCondition {
    <#
    .SYNOPSIS
        Tests one condition (with any * already replaced) against the history.
        Returns Met, Value (what was compared) and Current (latest reading).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $History,
        [Parameter(Mandatory)][hashtable] $Condition,
        [Parameter(Mandatory)][string] $Metric,
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][timespan] $StaleAfter
    )
    $no = [pscustomobject]@{ Met = $false; Value = $null; Current = $null }
    $latest = Get-PulseLatest $History $Metric
    if ($null -eq $latest -or ($Now - $latest.Time) -gt $StaleAfter) { return $no }
    $op = [string]$Condition.Op
    if ($op -eq 'rising') {
        $window = ConvertTo-PulseTimeSpan $Condition.Window
        $t = Get-PulseTrend -History $History -Name $Metric -Now $Now -Window $window
        if ($null -eq $t) { return $no }
        $minFit = if ($Condition.ContainsKey('MinFit')) { [double]$Condition.MinFit } else { 0.5 }
        $maxDrop = if ($Condition.ContainsKey('MaxDropPct')) { [double]$Condition.MaxDropPct } else { 100.0 }
        # Most of the window must have data, or a fresh start would look like a sudden climb.
        $met = $t.Coverage -ge 0.9 -and $t.Change -ge [double]$Condition.MinChange -and $t.SlopePerHour -gt 0 -and
        $t.Fit -ge $minFit -and $t.MaxDropPct -le $maxDrop
        return [pscustomobject]@{ Met = [bool]$met; Value = $t.Change; Current = $latest.Value }
    }
    $v = $latest.Value
    $limit = [double]$Condition.Value
    $met = switch ($op) {
        '>' { $v -gt $limit }
        '>=' { $v -ge $limit }
        '<' { $v -lt $limit }
        '<=' { $v -le $limit }
        default { $false }
    }
    return [pscustomobject]@{ Met = [bool]$met; Value = $v; Current = $v }
}

function Get-PulseWildcardMatch {
    # Names that fill the * in Pattern from the history, minus the Exclude list (wildcards allowed).
    param([hashtable] $History, [string] $Pattern, [object[]] $Exclude)
    $parts = $Pattern.Split('*')
    $rx = '^' + [regex]::Escape($parts[0]) + '(.+)' + [regex]::Escape($parts[1]) + '$'
    foreach ($name in @($History.Keys)) {
        $m = [regex]::Match($name, $rx)
        if (-not $m.Success) { continue }
        $app = $m.Groups[1].Value
        $skip = $false
        foreach ($x in @($Exclude)) { if ($x -and $app -like [string]$x) { $skip = $true; break } }
        if (-not $skip) { $app }
    }
}

function Format-PulseNumber {
    param($Value)
    if ($null -eq $Value) { return '?' }
    $d = [double]$Value
    if ([math]::Abs($d) -ge 10 -or $d -eq [math]::Truncate($d)) { return ('{0:N0}' -f $d) }
    return ('{0:N1}' -f $d)
}

function Format-PulseText {
    <#
    .SYNOPSIS
        Fills {app}, {for}, {v1}..{vN} (compared values) and {c1}..{cN} (latest readings).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string] $Text, [string] $App, [string] $For, [object[]] $Result)
    if (-not $Text) { return '' }
    $out = $Text.Replace('{app}', [string]$App).Replace('{for}', [string]$For)
    for ($i = 0; $i -lt @($Result).Count; $i++) {
        $out = $out.Replace(('{{v{0}}}' -f ($i + 1)), (Format-PulseNumber $Result[$i].Value))
        $out = $out.Replace(('{{c{0}}}' -f ($i + 1)), (Format-PulseNumber $Result[$i].Current))
    }
    return $out
}

function Initialize-PulseState {
    <#
    .SYNOPSIS
        Evaluation state. TrueSince lives in memory only; LastAlert is saved so a restart
        doesn't repeat an alert that is still cooling down.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([hashtable] $LastAlert = @{})
    return @{ TrueSince = @{}; LastAlert = $LastAlert; LastEval = $null }
}

function ConvertFrom-PulseStateTime {
    # ISO text or DateTime (ConvertFrom-Json in PowerShell 7 makes DateTimes, L-010) to DateTime.
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToLocalTime() }
    return [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
}

function Invoke-PulseEvaluation {
    <#
    .SYNOPSIS
        Runs every signature against the history at Now and emits an alert object for each one
        that has held for its For time and is out of its Cooldown.
    .PARAMETER GapAfter
        If the last evaluation was longer ago than this (sleep, hibernate), every running timer
        starts again, so a laptop waking up warm doesn't alert at once.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Signatures,
        [Parameter(Mandatory)][hashtable] $History,
        [Parameter(Mandatory)][hashtable] $State,
        [Parameter(Mandatory)][datetime] $Now,
        [Parameter(Mandatory)][timespan] $StaleAfter,
        [timespan] $GapAfter = [timespan]::FromMinutes(5)
    )
    if ($null -ne $State.LastEval -and ($Now - $State.LastEval) -gt $GapAfter) { $State.TrueSince.Clear() }
    $State.LastEval = $Now
    $seen = @{}
    foreach ($sig in $Signatures) {
        $conditions = @(Get-PulseConditionList $sig)
        $pattern = $null
        foreach ($c in $conditions) { if (-not $c.ContainsKey('Event') -and ([string]$c.Metric).Contains('*')) { $pattern = [string]$c.Metric; break } }
        # A signature without a * runs once, with no app. Not '$apps = if ... else { @($null) }':
        # that unrolls to $null and foreach runs zero times (L-001).
        if ($pattern) {
            $exclude = if ($sig.ContainsKey('Exclude')) { @($sig.Exclude) } else { @() }
            $apps = @(Get-PulseWildcardMatch -History $History -Pattern $pattern -Exclude $exclude)
        }
        else { $apps = @('') }
        $for = if ($sig.ContainsKey('For')) { ConvertTo-PulseTimeSpan $sig.For } else { [timespan]::Zero }
        $cooldown = if ($sig.ContainsKey('Cooldown')) { ConvertTo-PulseTimeSpan $sig.Cooldown } else { [timespan]::FromHours(6) }
        foreach ($app in $apps) {
            $key = if ($app) { '{0}|{1}' -f $sig.Id, $app } else { [string]$sig.Id }
            $seen[$key] = $true
            $results = New-Object System.Collections.Generic.List[object]
            $allMet = $true
            $i = 0
            foreach ($c in $conditions) {
                $i++
                $metric = if ($c.ContainsKey('Event')) { Get-PulseEventKey $sig.Id $i } else { ([string]$c.Metric).Replace('*', [string]$app) }
                $r = Test-PulseCondition -History $History -Condition $c -Metric $metric -Now $Now -StaleAfter $StaleAfter
                $results.Add($r)
                if (-not $r.Met) { $allMet = $false }
            }
            if (-not $allMet) { $State.TrueSince.Remove($key); continue }
            if (-not $State.TrueSince.ContainsKey($key)) { $State.TrueSince[$key] = $Now }
            if (($Now - $State.TrueSince[$key]) -lt $for) { continue }
            if ($State.LastAlert.ContainsKey($key)) {
                $last = ConvertFrom-PulseStateTime $State.LastAlert[$key]
                if (($Now - $last) -lt $cooldown) { continue }
            }
            $State.LastAlert[$key] = $Now.ToString('o')
            $forText = Format-PulseTimeSpan $for
            $res = $results.ToArray()
            [pscustomobject]@{
                Time        = $Now.ToString('o')
                Id          = [string]$sig.Id
                Key         = $key
                App         = $(if ($app) { $app } else { $null })
                Severity    = $(if ($sig.ContainsKey('Severity')) { [string]$sig.Severity } else { 'Warn' })
                Title       = Format-PulseText -Text ([string]$sig.Title) -App $app -For $forText -Result $res
                Message     = Format-PulseText -Text ([string]$sig.Message) -App $app -For $forText -Result $res
                Fix         = $(if ($sig.ContainsKey('Fix')) { Format-PulseText -Text ([string]$sig.Fix) -App $app -For $forText -Result $res } else { '' })
                Values      = @($res | ForEach-Object { $_.Value })
            }
        }
    }
    foreach ($k in @($State.TrueSince.Keys)) { if (-not $seen.ContainsKey($k)) { $State.TrueSince.Remove($k) } }
}

#endregion

Export-ModuleMember -Function ConvertTo-PulseTimeSpan, Format-PulseTimeSpan, Test-PulseSignature, Import-PulseSignature,
Initialize-PulseHistory, Add-PulseSample, Get-PulseTrend, Get-PulseEventQuery, Get-PulseMaxWindow, Test-PulseCondition,
Format-PulseText, Initialize-PulseState, ConvertFrom-PulseStateTime, Invoke-PulseEvaluation
