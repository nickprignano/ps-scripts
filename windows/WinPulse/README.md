# WinPulse

A small background watcher for a Windows 11 laptop. It keeps an eye on health and performance,
matches what it sees against **signatures** of known problems, and shows a notification with the
cause and the fix. It never changes anything. Research project, use at your own risk, no warranty.

WinPulse is the pulse; [WinHealth](../WinHealth.ps1) is the checkup. When WinPulse alerts, run
`WinHealth.ps1 -Investigate` for the deep look.

## Try it, then install it

From a normal (not elevated) PowerShell window in this folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -Once       # one sample, which signatures match now
powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -TestAlert  # does a notification reach you?
powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -Install    # copy and start it
powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -Status     # running? own CPU? recent alerts
powershell -ExecutionPolicy Bypass -File .\WinPulse.ps1 -Uninstall  # remove (logs are kept)
```

`-Install` copies WinPulse, its signatures and the ScriptKit module to
`%LOCALAPPDATA%\Programs\WinPulse` and registers a scheduled task named `WinPulse` that runs as you:

- at sign-in, and every 5 minutes as a watchdog (a second copy sees the first and exits at once);
- in Windows PowerShell 5.1, which can show real Windows notifications, through `conhost --headless`
  so no console window flashes up;
- at below-normal priority, with no time limit, on battery too.

Run `-Install` again after pulling changes to update the installed copy.

**Why not elevated:** an elevated window can belong to a separate admin account. A task registered
from there would run as that account, and its notifications would never reach your desktop.
Everything WinPulse reads is readable by a normal user, so it doesn't need admin.

## What it watches

Every 30 seconds: CPU load and speed (% of rated), ACPI temperature, free and committed memory,
power source and battery. Every 2 minutes: memory per app (apps over 50 MB) and event-log counts.
It keeps up to a few hours in memory, and a CSV line per sample on disk.

| Signature | Alerts when | Default |
| --- | --- | --- |
| `cpu.heat-throttle` | 95 C or more **and** below 90% of rated speed **and** busy **and** plugged in, for 5 min | Warn, 2 h cooldown |
| `cpu.heat-critical` | 99 C or more for 2 min | Problem, 1 h |
| `cpu.firmware-limit` | 3 or more "speed limited by system firmware" events (Kernel-Processor-Power 37) in 6 h | Warn, 12 h |
| `shell.startmenu-leak` | Start menu process over 1 GB for 15 min (normal is under 300 MB) | Warn, 12 h |
| `mem.app-leak` | Any app up 500 MB or more over 3 h, steadily (fit 0.8+), never giving back over 5%, and over 800 MB | Info, 12 h |

Hot alone doesn't alert: a gaming laptop under load at 96 C and 98% of rated speed is working as
designed. The heat signature needs the speed to drop too.

After an unexpected restart (Kernel-Power 41 since it last ran), WinPulse also tells you, with its
last readings from before it. That is as close to out of band as a script gets: if Windows freezes,
WinPulse freezes with it, but the log shows what led up to it.

## Signatures are data

Each signature is a `.psd1` file in `signatures/`. All its conditions must hold for `For`, then it
alerts, then waits `Cooldown` before alerting again.

```powershell
@{
    Id         = 'cpu.heat-throttle'
    Title      = 'CPU is slowing down from heat'
    Severity   = 'Warn'                      # Info, Warn or Problem
    Conditions = @(
        @{ Metric = 'temp.c'; Op = '>='; Value = 95 }
        @{ Metric = 'cpu.perf'; Op = '<'; Value = 90 }
    )
    For        = '5m'
    Cooldown   = '2h'
    Message    = 'For {for} the CPU has been at {v1} C and only {v2}% of its rated speed.'
    Fix        = 'Turn on a performance or full-fan mode in the laptop maker''s control app.'
}
```

Condition kinds:

- **Threshold:** `@{ Metric = 'mem.availMB'; Op = '<'; Value = 1024 }` (`>`, `>=`, `<`, `<=`).
- **Rising:** `@{ Metric = 'proc.*.privMB'; Op = 'rising'; Window = '3h'; MinChange = 500; MinFit = 0.8; MaxDropPct = 5 }`.
  `MinFit` is how straight the climb is (R squared, 0 to 1), `MaxDropPct` the biggest fall allowed
  from a peak. It needs 90% of the window watched before it can match.
- **Event count:** `@{ Event = @{ LogName = 'System'; ProviderName = '...'; Id = 37 }; Window = '6h'; Op = '>='; Value = 3 }`.

A `*` in a metric name runs the signature once per app, and `Exclude = @('vmmem*')` skips some.
Text can use `{app}`, `{for}`, `{v1}`..`{vN}` (the value each condition compared) and
`{c1}`..`{cN}` (its latest reading).

Metrics: `cpu.util`, `cpu.perf`, `temp.c`, `mem.availMB`, `mem.commitPct`, `power.onBattery`,
`power.batteryPct`, `proc.<name>.privMB`, `self.cpuPct`.

**Tuning without editing the repo:** copy a signature to `%LOCALAPPDATA%\WinPulse\signatures` and
change the copy. A file there with the same `Id` wins; `Enabled = $false` turns one off. New files
there add signatures. `-Once` and `-Status` list any file that was skipped, and why.

## Files

All in `%LOCALAPPDATA%\WinPulse`: `samples-YYYYMMDD.csv` (kept 14 days), `alerts.jsonl`,
`watcher.log`, `heartbeat.json` (includes WinPulse's own CPU and memory use) and `state.json`.

## Limits

- English Windows only for now: performance counter names are English.
- Temperature is the ACPI thermal zone, the only sensor Windows exposes without a driver. Some
  laptops report a coarse or fixed value there; `-Once` shows what yours reports.
- Notifications show as coming from "Windows PowerShell".
- Tests (`windows/tests/WinPulse.Tests.ps1`) cover the engine with simulated samples. The sampler
  and notifications need a real Windows run.

## Next

Learned baselines (what is normal for this machine at this load), so thresholds tune themselves.
