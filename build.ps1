#Requires -Version 7.4
# Research project, use at your own risk, no warranty.
<#
.SYNOPSIS
    Lints and tests the script kit with pinned tool versions. Use this instead of bare Invoke-Pester.

.DESCRIPTION
    Lesson L-004: a bare Invoke-Pester on Windows can start Windows PowerShell 5.1 or pick up
    whichever Pester is installed. This script runs in PowerShell 7, requires the pinned Pester and
    PSScriptAnalyzer versions, and fails with the install command if they are missing.

    -Task Lint   PSScriptAnalyzer with the kit settings and custom rules, plus the 5.1 profile
                 on scripts that declare #Requires -Version 5.1.
    -Task Test   Pester on kit/tests, github/tests and the WinPulse engine tests.
    -Task All    both (default).

    To run the tests under Windows PowerShell 5.1 as well (CI does):
        powershell -NoProfile -Command "Import-Module Pester -RequiredVersion 6.2.0; Invoke-Pester kit/tests"
#>
[CmdletBinding()]
param(
    [ValidateSet('All', 'Lint', 'Test')][string] $Task = 'All',
    # Lint these paths instead of the kit (e.g. a new script built from a template).
    [string[]] $Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$PesterVersion = '6.2.0'
$AnalyzerVersion = '1.24.0'

function Import-PinnedModule {
    param([string] $Name, [string] $Version)
    $found = Get-Module -ListAvailable -Name $Name | Where-Object { $_.Version -eq [version]$Version }
    if (-not $found) {
        throw "$Name $Version is required. Install it with: Install-Module $Name -RequiredVersion $Version -Scope CurrentUser -Force"
    }
    Import-Module -Name $Name -RequiredVersion $Version -Force
}

Push-Location $PSScriptRoot
try {
    $failed = $false
    if ($Task -in 'All', 'Lint') {
        Import-PinnedModule -Name PSScriptAnalyzer -Version $AnalyzerVersion
        $settings = Join-Path (Join-Path 'kit' 'analyzer') 'PSScriptAnalyzerSettings.psd1'
        $compat = Join-Path (Join-Path 'kit' 'analyzer') 'WindowsPowerShell51.psd1'
        $targets = @(if ($Path) { $Path } else {
            @(Get-ChildItem -Path 'kit', 'github', (Join-Path 'windows' 'WinPulse'), 'build.ps1' -Recurse -Include '*.ps1', '*.psm1' -File |
                    Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' } | ForEach-Object FullName)
        })   # @() around the whole if: one -Path value would otherwise unroll to a string (L-001)
        foreach ($t in $targets) {
            $findings = @(Invoke-ScriptAnalyzer -Path $t -Settings $settings)
            $text = (Get-Content -LiteralPath $t -TotalCount 3) -join "`n"
            if ($text -match '(?im)^#requires -version 5\.1') { $findings += @(Invoke-ScriptAnalyzer -Path $t -Settings $compat) }
            foreach ($f in $findings) {
                Write-Host ('{0}:{1} [{2}] {3}' -f $t, $f.Line, $f.RuleName, $f.Message) -ForegroundColor Red
                $failed = $true
            }
        }
        if (-not $failed) { Write-Host "Lint: $($targets.Count) file(s) clean." -ForegroundColor Green }
    }
    if ($Task -in 'All', 'Test') {
        Import-PinnedModule -Name PSScriptAnalyzer -Version $AnalyzerVersion
        Import-PinnedModule -Name Pester -Version $PesterVersion
        $config = New-PesterConfiguration
        $config.Run.Path = @((Join-Path 'kit' 'tests'), (Join-Path 'github' 'tests'), (Join-Path (Join-Path 'windows' 'tests') 'WinPulse.Tests.ps1'))
        $config.Run.PassThru = $true
        $config.Output.Verbosity = 'Detailed'
        $result = Invoke-Pester -Configuration $config
        if ($result.FailedCount -gt 0) { $failed = $true }
    }
    if ($failed) { exit 1 }
} finally {
    Pop-Location
}
