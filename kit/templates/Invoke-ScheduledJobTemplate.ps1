#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    TEMPLATE: a job that runs unattended on a schedule, with a run record and clear exit codes.

.DESCRIPTION
    Copy this file, rename it, and put the work in the "Job" section. The rest stays.

    Run it by hand first. When it works, register it with -Register: it creates a Windows
    scheduled task that runs this script as you, daily at -At, in PowerShell 7 if installed
    (else Windows PowerShell 5.1). -WhatIf shows the task without creating it.

    Unattended rules (CONVENTIONS.md, Scheduled jobs):
      - Never prompt. Secrets come from a source that works without a person: Bitwarden with
        BW_SESSION already set for the task, Key Vault with a managed identity, or an
        environment variable as the last, warned fallback.
      - Write a run record every time, success or not.
      - Exit codes: 0 success, 1 failed, 2 ran but something needs attention.

.PARAMETER Register
    Create or update the scheduled task for this script, then exit.
.PARAMETER At
    Daily start time for -Register, e.g. '07:30'.
.PARAMETER OutDir
    Where run records go. Default: %LOCALAPPDATA%\<ScriptName>.
.PARAMETER SecretName
    Bitwarden item name (or Key Vault secret name) the job reads, if it needs one.
.PARAMETER KitPath
    Path to ScriptKit.psd1. Default: the copy in this repo, else an installed ScriptKit module.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $Register,
    [string] $At = '07:30',
    [string] $OutDir,
    [string] $SecretName,
    [string] $KitPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ScriptName = [IO.Path]::GetFileNameWithoutExtension($PSCommandPath)

# $PSScriptRoot is empty in param defaults under Windows PowerShell 5.1 -File (L-012), so resolve here.
if (-not $KitPath) {
    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Path $MyInvocation.MyCommand.Path -Parent }
    $KitPath = Join-Path (Join-Path (Split-Path -Path $scriptDir -Parent) 'ScriptKit') 'ScriptKit.psd1'
}
if (Test-Path -LiteralPath $KitPath) { Import-Module $KitPath -Force } else { Import-Module ScriptKit }

if ($Register) {
    if (-not (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue)) {
        throw 'Register-ScheduledTask is only available on Windows.'
    }
    $shell = (Get-Command pwsh -ErrorAction SilentlyContinue | Select-Object -First 1)
    $exe = if ($shell) { $shell.Source } else { Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe' }
    $taskArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    if ($SecretName) { $taskArgs += ' -SecretName "{0}"' -f $SecretName }
    $action = New-ScheduledTaskAction -Execute $exe -Argument $taskArgs
    $trigger = New-ScheduledTaskTrigger -Daily -At ([datetime]::ParseExact($At, 'HH:mm', $null))
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew
    if ($PSCmdlet.ShouldProcess($ScriptName, "Register daily scheduled task at $At running $exe")) {
        $null = Register-ScheduledTask -TaskName $ScriptName -Action $action -Trigger $trigger -Settings $settings -Force
        Write-Host "Registered scheduled task '$ScriptName' (daily at $At)."
    }
    exit 0
}

if (-not $OutDir) {
    $base = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $base) { $base = $HOME }
    $OutDir = Join-Path $base $ScriptName
}

$record = Open-KitRunRecord -Name $ScriptName -Directory $OutDir -Parameters $PSBoundParameters
$exitCode = 0
try {
    $secret = $null
    if ($SecretName) {
        $secret = Get-KitSecret -Name $SecretName -Source Bitwarden, Environment `
            -EnvironmentVariable (($SecretName -replace '[^A-Za-z0-9]', '_').ToUpperInvariant()) -NonInteractive
        if (-not $secret) {
            Add-KitRunStep -Record $record -Name 'read secret' -Status Failed -Detail "No source had '$SecretName'."
            throw "Secret '$SecretName' is not available to this unattended run."
        }
        Add-KitRunStep -Record $record -Name 'read secret' -Status Succeeded
    }

    # ---- Job: replace this section ------------------------------------------------------------
    $drive = New-Object System.IO.DriveInfo([IO.Path]::GetPathRoot($HOME))
    $free = [math]::Round($drive.AvailableFreeSpace / 1GB, 1)
    Add-KitRunStep -Record $record -Name 'measure free space' -Status Succeeded -Detail "$free GB free"
    if ($free -lt 10) { $exitCode = 2 }
    # ---- End of job ---------------------------------------------------------------------------

    $outcome = if ($exitCode -eq 0) { 'Succeeded' } else { 'Partial' }
    $null = Complete-KitRunRecord -Record $record -Outcome $outcome
} catch {
    Add-KitRunStep -Record $record -Name 'job' -Status Failed -Detail $_.Exception.Message
    $null = Complete-KitRunRecord -Record $record -Outcome Failed
    Write-Error $_.Exception.Message -ErrorAction Continue
    $exitCode = 1
}
exit $exitCode
