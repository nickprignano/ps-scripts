#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    TEMPLATE: a read-only check that writes a report, with opt-in fixes applied one at a time.

.DESCRIPTION
    Copy this file, rename it (Verb-Noun, e.g. Test-PrinterHealth.ps1), then edit only the
    $Checks list. The engine at the bottom stays as it is.

    Default run: every check runs read-only, results print to the console, and a JSON and an
    HTML report are written. Nothing on the machine changes.

    -Fix: for each failed check that has a fix, you are asked before it runs (one at a time).
    A backup is taken first where the check defines one, and the run record lists every step.
    -WhatIf shows what would change. Fixes that need admin are skipped in a normal window and
    say so.

    Each check is data, not code paths (HardeningKitty's idea):
      Id          stable identifier, e.g. 'disk.free'
      Category    group heading in the report
      Check       what is being checked, in plain words
      Test        scriptblock returning @{ Status = 'Pass'|'Fail'|'Warn'|'Unknown'; Value; Detail; Items }
      Advice      what the reader should do about a Fail or Warn
      Fix         optional scriptblock that changes the machine
      Backup      optional scriptblock run before Fix; returns where the backup is
      NeedsAdmin  fix needs an elevated window
      Irreversible  the fix can't be undone (say so plainly)

.PARAMETER Fix
    Offer each available fix, one at a time.
.PARAMETER OutDir
    Where reports and the run record go. Default: Documents\<ScriptName>.
.PARAMETER NoOpen
    Don't open the HTML report when done.
.PARAMETER KitPath
    Path to ScriptKit.psd1. Default: the copy in this repo, else an installed ScriptKit module.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $Fix,
    [string] $OutDir,
    [switch] $NoOpen,
    [string] $KitPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ScriptVersion = '0.1.0'
$ScriptName = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)

# $PSScriptRoot is empty in param defaults under Windows PowerShell 5.1 -File (L-012), so resolve here.
if (-not $KitPath) {
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Path $MyInvocation.MyCommand.Path -Parent }
    $KitPath = Join-Path (Join-Path (Split-Path -Path $scriptDir -Parent) 'ScriptKit') 'ScriptKit.psd1'
}
if (Test-Path -LiteralPath $KitPath) { Import-Module $KitPath -Force } else { Import-Module ScriptKit }

# ---- Checks: edit this list -------------------------------------------------------------------
$Checks = @(
    @{
        Id       = 'example.temp-free'
        Category = 'Example'
        Check    = 'Temp folder has under 1,000 files'
        Test     = {
            $count = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -File -ErrorAction SilentlyContinue).Count
            $status = if ($count -lt 1000) { 'Pass' } else { 'Warn' }
            @{ Status = $status; Value = "$count files" }
        }
        Advice   = 'Old temp files are safe to delete when no program is using them.'
    }
    @{
        Id       = 'example.powershell'
        Category = 'Example'
        Check    = 'PowerShell 7 is available'
        Test     = {
            if (Get-Command pwsh -ErrorAction SilentlyContinue) { @{ Status = 'Pass'; Value = 'installed' } }
            else { @{ Status = 'Warn'; Value = 'not found' } }
        }
        Advice   = 'Install it with: winget install Microsoft.PowerShell'
    }
)
# ---- End of checks ----------------------------------------------------------------------------

if (-not $OutDir) {
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if (-not $docs) { $docs = $HOME }
    $OutDir = Join-Path $docs $ScriptName
}

# Preference variables such as -WhatIf don't flow into module functions, so pass it on explicitly.
$whatIf = [bool]$WhatIfPreference
$record = Open-KitRunRecord -Name $ScriptName -Directory $OutDir -Parameters $PSBoundParameters
Clear-KitCheckResult -WhatIf:$false
$failed = New-Object System.Collections.Generic.List[hashtable]

foreach ($c in $Checks) {
    try {
        $r = & $c.Test
        $status = [string]$r.Status
        if ($status -notin 'Pass', 'Fail', 'Warn', 'Unknown', 'Skip') { $status = 'Unknown' }
    } catch {
        $r = @{ Detail = "Check failed to run: $($_.Exception.Message)" }
        $status = 'Unknown'
    }
    $value = if ($r.ContainsKey('Value')) { [string]$r.Value } else { '' }
    $detail = if ($r.ContainsKey('Detail')) { [string]$r.Detail } else { '' }
    $items = if ($r.ContainsKey('Items')) { @($r.Items) } else { @() }
    $advice = if ($c.ContainsKey('Advice')) { [string]$c.Advice } else { '' }
    $needsAdmin = $c.ContainsKey('NeedsAdmin') -and $c.NeedsAdmin
    Add-KitCheckResult -Id $c.Id -Category $c.Category -Check $c.Check -Status $status `
        -Value $value -Detail $detail -Advice $advice -Items $items -NeedsAdmin:$needsAdmin
    if ($status -in 'Fail', 'Warn' -and $c.ContainsKey('Fix')) { $failed.Add($c) }
}

if ($Fix) {
    foreach ($c in $failed) {
        $fixArgs = @{
            Id           = $c.Id
            Description  = "$($c.Check): $($c.Advice)"
            Fix          = $c.Fix
            NeedsAdmin   = ($c.ContainsKey('NeedsAdmin') -and $c.NeedsAdmin)
            Irreversible = ($c.ContainsKey('Irreversible') -and $c.Irreversible)
            Record       = $record
            WhatIf       = $whatIf
        }
        if ($c.ContainsKey('Backup')) { $fixArgs.Backup = $c.Backup }
        if (Invoke-KitFix @fixArgs) {
            # Re-run the check so the report shows the state after the fix.
            $after = & $c.Test
            if ($after.Status -eq 'Pass') {
                Add-KitCheckResult -Id "$($c.Id).after-fix" -Category $c.Category -Check "$($c.Check) (after fix)" -Status Fixed -Value ([string]$after.Value)
            }
        }
    }
} elseif ($failed.Count -gt 0) {
    Write-Host ''
    Write-Host ("{0} issue(s) have a fix. Run again with -Fix to review them one at a time." -f $failed.Count) -ForegroundColor Cyan
}

Write-KitCheckSummary
$paths = Export-KitReport -Directory $OutDir -Name $ScriptName -Title $ScriptName -Version $ScriptVersion -WhatIf:$whatIf
$outcome = if (@(Get-KitCheckResult -Status Fail).Count -gt 0) { 'Partial' } else { 'Succeeded' }
$null = Complete-KitRunRecord -Record $record -Outcome $outcome -WhatIf:$whatIf
Write-Host "Report: $($paths.Html)"
if (-not $NoOpen -and -not $whatIf -and (Test-KitInteractive) -and (Test-Path -LiteralPath $paths.Html)) {
    Invoke-Item -LiteralPath $paths.Html
}
