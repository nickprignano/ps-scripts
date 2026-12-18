# Research project, use at your own risk, no warranty.
@{
    RootModule        = 'ScriptKit.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = '6f4f0c7e-2a8b-4d61-9a43-2f5f2d8e1c11'
    Author            = 'nickprignano'
    Description       = 'Shared building blocks for Nick''s PowerShell scripts: secrets, check results, reports, run records, retries, native calls and safe file writes. Research project, use at your own risk, no warranty.'
    PowerShellVersion = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport = @(
        'Test-KitIsAdmin', 'Test-KitInteractive', 'Update-KitSessionPath', 'Assert-KitTool',
        'Invoke-KitNative', 'Test-KitTransientError', 'Invoke-KitWithRetry',
        'Write-KitUtf8File',
        'Get-KitSecret', 'New-KitBwSecret',
        'Clear-KitCheckResult', 'Add-KitCheckResult', 'Get-KitCheckResult', 'Write-KitCheckSummary', 'Export-KitReport',
        'Open-KitRunRecord', 'Add-KitRunStep', 'Complete-KitRunRecord', 'Invoke-KitFix',
        'New-KitPullRequest'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    PrivateData       = @{ PSData = @{ Tags = @('scripting', 'kit'); ProjectUri = 'https://github.com/nickprignano/ps-scripts' } }
}
