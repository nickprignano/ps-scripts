# Research project, use at your own risk, no warranty.
# Any app whose memory climbs steadily for hours without ever giving much back.
# The * is filled with each process name. Exclude takes wildcards.
@{
    Id         = 'mem.app-leak'
    Title      = '{app} keeps using more memory'
    Severity   = 'Info'
    Conditions = @(
        @{ Metric = 'proc.*.privMB'; Op = 'rising'; Window = '3h'; MinChange = 500; MinFit = 0.8; MaxDropPct = 5 }
        @{ Metric = 'proc.*.privMB'; Op = '>'; Value = 800 }
    )
    # StartMenuExperienceHost has its own signature. vmmem is the WSL / Hyper-V VM, which grows by design.
    Exclude    = @('StartMenuExperienceHost', 'Memory Compression', 'System', 'Registry', 'Idle', 'Secure System', 'vmmem*', 'MsMpEng')
    For        = '0s'
    Cooldown   = '12h'
    Message    = '{app} grew by {v1} MB over the last 3 hours without dropping, and now holds {c2} MB.'
    Fix        = 'Save your work and restart {app}. If it keeps happening, look for an update for it.'
}
