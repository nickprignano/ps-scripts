#Requires -Version 7.4
# Research project, use at your own risk, no warranty.
# Engine tests for WinPulse. Offline, any OS: they feed made-up samples to the engine and check
# which signatures alert. The Windows sampler in WinPulse.ps1 is only parsed here.

BeforeAll {
    $script:Root = Join-Path (Split-Path $PSScriptRoot -Parent) 'WinPulse'
    Import-Module (Join-Path $script:Root 'WinPulse.psm1') -Force
    $script:Shipped = (Import-PulseSignature -Path (Join-Path $script:Root 'signatures')).Signatures
    function Get-Sig([string] $Id) { $script:Shipped | Where-Object { $_.Id -eq $Id } }

    # Runs Minutes of samples every 30 s through the engine and returns every alert raised.
    # $Metric is a scriptblock that gets the minute number and returns a hashtable of metrics.
    function Invoke-Simulation {
        param([object[]] $Signatures, [double] $Minutes, [scriptblock] $Metric, [hashtable] $State, [datetime] $Start = [datetime]'2026-12-30T12:00:00')
        if (-not $State) { $State = Initialize-PulseState }
        $h = Initialize-PulseHistory
        $steps = [int]($Minutes * 2)
        for ($i = 0; $i -le $steps; $i++) {
            $now = $Start.AddSeconds(30 * $i)
            Add-PulseSample -History $h -Time $now -Metric (& $Metric ($i / 2.0)) -MaxAge ([timespan]::FromHours(4))
            Invoke-PulseEvaluation -Signatures $Signatures -History $h -State $State -Now $now -StaleAfter ([timespan]::FromMinutes(6))
        }
    }
    $script:Busy = @{ 'cpu.util' = 80; 'power.onBattery' = 0 }
}

Describe 'Durations' {
    It 'reads <Text>' -ForEach @(
        @{ Text = '90s'; Seconds = 90 }, @{ Text = '5m'; Seconds = 300 }, @{ Text = '3h'; Seconds = 10800 },
        @{ Text = '1d'; Seconds = 86400 }, @{ Text = '45'; Seconds = 45 }, @{ Text = ' 2 M '; Seconds = 120 }
    ) {
        (ConvertTo-PulseTimeSpan $Text).TotalSeconds | Should -Be $Seconds
    }
    It 'rejects nonsense' { { ConvertTo-PulseTimeSpan 'soon' } | Should -Throw '*Not a duration*' }
}

Describe 'Signature files' {
    It 'ships five valid signatures' {
        $set = Import-PulseSignature -Path (Join-Path $script:Root 'signatures')
        @($set.Problems).Count | Should -Be 0
        @($set.Signatures).Count | Should -Be 5
    }
    It 'flags a bad signature and says why' {
        $bad = @{ Id = 'Bad Id'; Title = 't'; Message = 'm'; Severity = 'Huge'; For = 'later'
            Conditions = @(@{ Metric = 'a.*.b.*'; Op = '~' }, @{ Metric = 'x'; Op = 'rising' }) }
        $errors = @(Test-PulseSignature -Signature $bad)
        $errors -join "`n" | Should -Match 'lower case'
        $errors -join "`n" | Should -Match 'Severity'
        $errors -join "`n" | Should -Match 'For:'
        $errors -join "`n" | Should -Match 'only one \*'
        $errors -join "`n" | Should -Match 'Op must be'
        $errors -join "`n" | Should -Match "'rising' needs a Window"
    }
    It 'lets a personal copy replace a shipped one by Id, or turn it off' {
        $mine = Join-Path $TestDrive 'mine'
        $null = New-Item -ItemType Directory -Path $mine
        $text = (Get-Content -Raw (Join-Path (Join-Path $script:Root 'signatures') 'cpu.heat-critical.psd1')).Replace('Value = 99', 'Value = 101')
        Set-Content -LiteralPath (Join-Path $mine 'hot.psd1') -Value $text
        Set-Content -LiteralPath (Join-Path $mine 'off.psd1') -Value "@{ Id = 'shell.startmenu-leak'; Title = 't'; Message = 'm'; Enabled = `$false; Conditions = @(@{ Metric = 'x'; Op = '>'; Value = 1 }) }"
        Set-Content -LiteralPath (Join-Path $mine 'broken.psd1') -Value '@{ Id = '
        $set = Import-PulseSignature -Path (Join-Path $script:Root 'signatures'), $mine
        @($set.Signatures).Count | Should -Be 4
        ($set.Signatures | Where-Object Id -EQ 'cpu.heat-critical').Conditions[0].Value | Should -Be 101
        @($set.Problems).Count | Should -Be 1
    }
}

Describe 'Overheating' {
    It 'stays quiet when hot but at full speed (96 C at 98%, normal heavy use)' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-throttle') -Minutes 30 -Metric { $script:Busy + @{ 'temp.c' = 96; 'cpu.perf' = 98 } })
        $alerts.Count | Should -Be 0
    }
    It 'alerts after 5 minutes hot and slow, once per cooldown' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-throttle') -Minutes 60 -Metric { $script:Busy + @{ 'temp.c' = 96; 'cpu.perf' = 85 } })
        $alerts.Count | Should -Be 1
        ([datetime]$alerts[0].Time - [datetime]'2026-12-30T12:00:00').TotalMinutes | Should -Be 5
        $alerts[0].Message | Should -Be 'For 5 minutes the CPU has been at 96 C and only 85% of its rated speed while busy.'
    }
    It 'does not alert before 5 minutes' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-throttle') -Minutes 10 -Metric {
                param($min) $script:Busy + @{ 'temp.c' = $(if (($min % 5) -lt 4) { 96 } else { 80 }); 'cpu.perf' = 85 } })
        $alerts.Count | Should -Be 0
    }
    It 'stays quiet on battery, where Windows slows the CPU on purpose' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-throttle') -Minutes 30 -Metric { @{ 'cpu.util' = 80; 'power.onBattery' = 1; 'temp.c' = 96; 'cpu.perf' = 70 } })
        $alerts.Count | Should -Be 0
    }
    It 'stays quiet when idle and slow' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-throttle') -Minutes 30 -Metric { @{ 'cpu.util' = 5; 'power.onBattery' = 0; 'temp.c' = 96; 'cpu.perf' = 40 } })
        $alerts.Count | Should -Be 0
    }
    It 'alerts at the limit after 2 minutes whatever the speed' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-critical') -Minutes 5 -Metric { @{ 'temp.c' = 100 } })
        $alerts.Count | Should -Be 1
        $alerts[0].Severity | Should -Be 'Problem'
    }
}

Describe 'Start menu leak' {
    It 'alerts after 15 minutes over 1 GB' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'shell.startmenu-leak') -Minutes 30 -Metric { @{ 'proc.StartMenuExperienceHost.privMB' = 1700 } })
        $alerts.Count | Should -Be 1
        $alerts[0].Message | Should -Match 'holding 1,?700 MB'
    }
    It 'stays quiet at a normal size' {
        @(Invoke-Simulation -Signatures (Get-Sig 'shell.startmenu-leak') -Minutes 30 -Metric { @{ 'proc.StartMenuExperienceHost.privMB' = 250 } }).Count | Should -Be 0
    }
}

Describe 'Any app leaking' {
    It 'names an app that climbs steadily for 3 hours' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'mem.app-leak') -Minutes 200 -Metric {
                param($min) @{ 'proc.slack.privMB' = 300 + 4 * $min; 'proc.Code.privMB' = 900 } })
        $alerts.Count | Should -Be 1
        $alerts[0].App | Should -Be 'slack'
        $alerts[0].Title | Should -Be 'slack keeps using more memory'
    }
    It 'stays quiet for an app that grows but gives memory back' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'mem.app-leak') -Minutes 240 -Metric {
                param($min) @{ 'proc.msedge.privMB' = 800 + 6 * ($min % 60) } })
        $alerts.Count | Should -Be 0
    }
    It 'skips excluded processes such as the WSL VM' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'mem.app-leak') -Minutes 200 -Metric {
                param($min) @{ 'proc.vmmemWSL.privMB' = 1000 + 10 * $min } })
        $alerts.Count | Should -Be 0
    }
    It 'needs most of the window watched first, so a fresh start is not a climb' {
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'mem.app-leak') -Minutes 90 -Metric {
                param($min) @{ 'proc.slack.privMB' = 300 + 20 * $min } })
        $alerts.Count | Should -Be 0
    }
}

Describe 'Firmware speed limits' {
    It 'alerts on the event count the sampler stores' {
        $sig = Get-Sig 'cpu.firmware-limit'
        $q = @(Get-PulseEventQuery -Signatures @($sig))
        $q.Count | Should -Be 1
        $q[0].Filter.Id | Should -Be 37
        $q[0].Window.TotalHours | Should -Be 6
        $key = $q[0].Key
        $alerts = @(Invoke-Simulation -Signatures $sig -Minutes 5 -Metric ([scriptblock]::Create("@{ '$key' = 4 }")))
        $alerts.Count | Should -Be 1
        $alerts[0].Message | Should -Match '^Windows logged 4 '
    }
}

Describe 'Engine rules' {
    It 'starts timers again after a gap such as sleep' {
        $sig = Get-Sig 'cpu.heat-critical'
        $state = Initialize-PulseState
        $h = Initialize-PulseHistory
        $t0 = [datetime]'2026-12-30T12:00:00'
        Add-PulseSample -History $h -Time $t0 -Metric @{ 'temp.c' = 100 }
        @(Invoke-PulseEvaluation -Signatures $sig -History $h -State $state -Now $t0 -StaleAfter ([timespan]::FromMinutes(6))).Count | Should -Be 0
        $t1 = $t0.AddMinutes(30)
        Add-PulseSample -History $h -Time $t1 -Metric @{ 'temp.c' = 100 }
        @(Invoke-PulseEvaluation -Signatures $sig -History $h -State $state -Now $t1 -StaleAfter ([timespan]::FromMinutes(6))).Count | Should -Be 0
    }
    It 'ignores readings that went stale' {
        $h = Initialize-PulseHistory
        $t0 = [datetime]'2026-12-30T12:00:00'
        Add-PulseSample -History $h -Time $t0 -Metric @{ 'temp.c' = 100 }
        $r = Test-PulseCondition -History $h -Condition @{ Metric = 'temp.c'; Op = '>'; Value = 90 } -Metric 'temp.c' -Now $t0.AddMinutes(10) -StaleAfter ([timespan]::FromMinutes(6))
        $r.Met | Should -BeFalse
    }
    It 'respects a cooldown saved before a restart' {
        $state = Initialize-PulseState -LastAlert @{ 'cpu.heat-critical' = '2026-12-30T11:50:00.0000000' }
        $alerts = @(Invoke-Simulation -Signatures (Get-Sig 'cpu.heat-critical') -Minutes 5 -Metric { @{ 'temp.c' = 100 } } -State $state)
        $alerts.Count | Should -Be 0
    }
    It 'drops history older than MaxAge' {
        $h = Initialize-PulseHistory
        $t0 = [datetime]'2026-12-30T12:00:00'
        for ($i = 0; $i -lt 10; $i++) { Add-PulseSample -History $h -Time $t0.AddMinutes($i * 10) -Metric @{ a = $i } -MaxAge ([timespan]::FromMinutes(30)) }
        $h['a'].V.Count | Should -Be 4
        $h['a'].V[0] | Should -Be 6
    }
    It 'reads a trend' {
        $h = Initialize-PulseHistory
        $t0 = [datetime]'2026-12-30T12:00:00'
        for ($i = 0; $i -le 60; $i++) { Add-PulseSample -History $h -Time $t0.AddMinutes($i) -Metric @{ a = 100 + $i } }
        $t = Get-PulseTrend -History $h -Name 'a' -Now $t0.AddMinutes(60) -Window ([timespan]::FromHours(1))
        $t.Change | Should -Be 60
        [math]::Round($t.SlopePerHour) | Should -Be 60
        [math]::Round($t.Fit, 3) | Should -Be 1
        $t.MaxDropPct | Should -Be 0
    }
}

Describe 'WinPulse.ps1' {
    It 'parses' {
        $tokens = $null; $errors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root 'WinPulse.ps1'), [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
    }
    It 'is ASCII, so Windows PowerShell 5.1 reads it without a BOM' {
        foreach ($f in @(Get-ChildItem -LiteralPath $script:Root -Recurse -File -Include '*.ps1', '*.psm1', '*.psd1')) {
            $bytes = [IO.File]::ReadAllBytes($f.FullName)
            @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because $f.Name
        }
    }
}
