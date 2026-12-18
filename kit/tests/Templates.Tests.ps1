#Requires -Version 5.1
# Research project, use at your own risk, no warranty.
# The templates must run as shipped, so a copy starts from working code.

BeforeAll {
    $script:Templates = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'templates'
}

Describe 'Invoke-CheckTemplate.ps1' {
    BeforeAll {
        $script:Check = Join-Path $script:Templates 'Invoke-CheckTemplate.ps1'
    }
    It 'runs read-only and writes a report and a run record' {
        $out = Join-Path $TestDrive 'check'
        & $script:Check -OutDir $out -NoOpen 6>$null
        $json = @(Get-ChildItem -LiteralPath $out -Filter 'Invoke-CheckTemplate-2*.json')
        $json.Count | Should -Be 1
        $report = [IO.File]::ReadAllText($json[0].FullName) | ConvertFrom-Json
        $report.schema | Should -Be 'scriptkit.report/1'
        @($report.results).Count | Should -Be 2
        @(Get-ChildItem -LiteralPath $out -Filter '*.html').Count | Should -Be 1
        $run = [IO.File]::ReadAllText((Get-ChildItem -LiteralPath $out -Filter '*-run-*.json')[0].FullName) | ConvertFrom-Json
        $run.schema | Should -Be 'scriptkit.run/1'
        @($run.steps).Count | Should -Be 0
    }
    It 'writes nothing under -WhatIf' {
        $out = Join-Path $TestDrive 'whatif'
        & $script:Check -OutDir $out -NoOpen -WhatIf 6>$null
        Test-Path -LiteralPath $out | Should -BeFalse
    }
}

Describe 'Invoke-ScheduledJobTemplate.ps1' {
    BeforeAll {
        $script:Job = Join-Path $script:Templates 'Invoke-ScheduledJobTemplate.ps1'
        $script:Shell = (Get-Process -Id $PID).Path
    }
    It 'runs unattended and writes a run record' {
        $out = Join-Path $TestDrive 'job'
        & $script:Shell -NoProfile -NonInteractive -File $script:Job -OutDir $out | Out-Null
        $LASTEXITCODE | Should -BeIn @(0, 2)
        $run = [IO.File]::ReadAllText((Get-ChildItem -LiteralPath $out -Filter '*-run-*.json')[0].FullName) | ConvertFrom-Json
        $run.outcome | Should -BeIn @('Succeeded', 'Partial')
        @($run.steps).name | Should -Contain 'measure free space'
    }
    It 'fails with exit code 1 and records why when its secret is missing' {
        $out = Join-Path $TestDrive 'job-secret'
        # Native stderr becomes an error record in 5.1 and throws under Stop (L-009), so allow it here.
        $ErrorActionPreference = 'Continue'
        & $script:Shell -NoProfile -NonInteractive -File $script:Job -OutDir $out -SecretName 'Kit Missing Secret' 2>$null | Out-Null
        $LASTEXITCODE | Should -Be 1
        $run = [IO.File]::ReadAllText((Get-ChildItem -LiteralPath $out -Filter '*-run-*.json')[0].FullName) | ConvertFrom-Json
        $run.outcome | Should -Be 'Failed'
        ($run.steps | Where-Object name -eq 'read secret').status | Should -Be 'Failed'
    }
}
