# Research project, use at your own risk, no warranty.
# The Start menu process normally holds 100 to 300 MB. Over 1 GB is a leak, whether or not it is
# still climbing, and a restart of the process gives the memory back. Seen at 1.7 GB on an
# Insider 26H2 build.
@{
    Id         = 'shell.startmenu-leak'
    Title      = 'Start menu is leaking memory'
    Severity   = 'Warn'
    Conditions = @(
        @{ Metric = 'proc.StartMenuExperienceHost.privMB'; Op = '>'; Value = 1024 }
    )
    For        = '15m'
    Cooldown   = '12h'
    Message    = 'The Start menu process is holding {v1} MB. It normally uses under 300 MB.'
    Fix        = 'End StartMenuExperienceHost in Task Manager (Details tab). Windows starts it again in a second with the memory freed.'
}
