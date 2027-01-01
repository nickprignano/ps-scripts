# Research project, use at your own risk, no warranty.
# Hot AND slow AND busy AND plugged in. Hot alone is normal for a gaming laptop under load
# (96 to 97 C at 98% of rated speed on Auto fans), so speed must also drop before this alerts.
# On battery Windows lowers speed on purpose, so that is left out.
@{
    Id         = 'cpu.heat-throttle'
    Title      = 'CPU is slowing down from heat'
    Severity   = 'Warn'
    Conditions = @(
        @{ Metric = 'temp.c'; Op = '>='; Value = 95 }
        @{ Metric = 'cpu.perf'; Op = '<'; Value = 90 }
        @{ Metric = 'cpu.util'; Op = '>='; Value = 25 }
        @{ Metric = 'power.onBattery'; Op = '<'; Value = 1 }
    )
    For        = '5m'
    Cooldown   = '2h'
    Message    = 'For {for} the CPU has been at {v1} C and only {v2}% of its rated speed while busy.'
    Fix        = 'Turn on a performance or full-fan mode in the laptop maker''s control app (such as MSI Center or Lenovo Vantage), keep the vents clear and the laptop on a hard surface. If it keeps happening, dust in the fans is the usual cause.'
}
