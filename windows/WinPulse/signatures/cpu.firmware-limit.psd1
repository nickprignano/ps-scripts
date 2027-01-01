# Research project, use at your own risk, no warranty.
# Kernel-Processor-Power event 37: "The speed of processor N is being limited by system firmware."
# A few a day can be normal; several within hours means something is holding the CPU back.
@{
    Id         = 'cpu.firmware-limit'
    Title      = 'Firmware is holding the CPU back'
    Severity   = 'Warn'
    Conditions = @(
        @{
            Event  = @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Processor-Power'; Id = 37 }
            Window = '6h'; Op = '>='; Value = 3
        }
    )
    For        = '0s'
    Cooldown   = '12h'
    Message    = 'Windows logged {v1} "processor speed limited by system firmware" events in the last 6 hours.'
    Fix        = 'Use the original charger (not USB-C or a lower wattage one), and set the laptop maker''s control app (such as MSI Center or Lenovo Vantage) to a performance mode. Then run WinHealth.ps1 -Investigate to see the speed under load.'
}
