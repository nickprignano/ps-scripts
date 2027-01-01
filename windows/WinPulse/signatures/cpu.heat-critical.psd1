# Research project, use at your own risk, no warranty.
# At 99 C or more the CPU is at its limit, whatever its speed.
@{
    Id         = 'cpu.heat-critical'
    Title      = 'CPU is at its temperature limit'
    Severity   = 'Problem'
    Conditions = @(
        @{ Metric = 'temp.c'; Op = '>='; Value = 99 }
    )
    For        = '2m'
    Cooldown   = '1h'
    Message    = 'The CPU has been at {v1} C for {for}.'
    Fix        = 'Turn on full fan speed now (Cooler Boost on MSI laptops), or close whatever is working the CPU hardest. Check the vents are not blocked.'
}
